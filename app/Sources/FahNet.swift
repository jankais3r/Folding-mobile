import Foundation
import UIKit
import CryptoKit

/// Folding@home network protocol, following fah-client-bastet's Unit.cpp:
///   assign:   POST https://assignN.foldingathome.org/api/assign  {data, signature, pub-key}
///   download: POST https://<ws>/api/assign  (the signed assignment) -> WU data (base64)
///   upload:   POST https://<ws>/api/results (or a collection server)  unit + results + data
///   dump:     POST https://<ws>/api/results  unit + results{status: dumped}
/// Signatures: RSA PKCS#1 v1.5 / SHA-256 over cbang's JSON text of the request objects.
/// Cores: every assignment names the exact core package (assignment.data.core url + sha256).
/// The app only folds a WU when that package is one bundled in this build (CoreInfo); any
/// other WU is returned to the server right away (dumped).
/// Note: the server certificates' signatures over assignments/WUs are not verified yet.
enum FahNet {
    // bastet also lists assign6, but its certificate doesn't name it (bastet skips certificate
    // checks; iOS doesn't), so it would only waste one of the three tries.
    static let assignServers = (1...5).map { "assign\($0).foldingathome.org" }
    static let clientVersion = "8.5.6"   // fah-client-bastet version this client follows
    static let unitFile = "unit.json"    // signed assignment + WU metadata (order preserved)
    static let stateFile = "mobile.json" // our own bookkeeping

    struct NetError: LocalizedError { let msg: String; var busy = false; var errorDescription: String? { msg } }
    /// Whether it may go well later: the server is busy, or wasn't reached. bastet tries again then, and only then.
    static func isTemporary(_ e: Error) -> Bool { e is HTTP.Failure || (e as? NetError)?.busy == true }

    static func isoNow() -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }

    /// Which identity a request is made for (see Identity): CPU work as macOS arm64, GPU work
    /// as a Windows x86-64 PC with an Intel Arc Pro B50.
    enum Slot: String {
        case cpu, gpu
        var identity: Identity { self == .gpu ? .gpu : .shared }
        static func of(_ dir: URL) -> Slot { Slot(rawValue: FahNet.state(dir)["slot"] as? String ?? "") ?? .cpu }
    }

    /// bastet numbers its requests per client, so each identity has its own counter
    static func nextWUNumber(_ slot: Slot) -> Int {
        let key = slot == .gpu ? "wuNumberGPU" : "wuNumber"
        let n = UserDefaults.standard.integer(forKey: key) + 1
        UserDefaults.standard.set(n, forKey: key)
        return n
    }

    // The PC the GPU identity presents (fah-client-bastet on Windows): Windows 11, an Intel
    // desktop CPU with no CPU work asked for (cpus 0), and the Arc Pro B50 as gpus.json lists it
    // (vendor 32902, device 57874, species 3). bastet reports the Windows version as major.minor
    // only, with 8 bits for each part: with the build number the server answers HTTP 400.
    // Intel's Windows OpenCL driver reports "OpenCL 3.0 NEO" and a 32.0.101.x driver; bastet keeps
    // the compute version and the first two numbers of the driver version. The GPU id is its PCI
    // bus:slot:function.
    static let gpuOSVersion = "10.0"
    static let gpuCPU: FJSON = .dict([
        ("cpu", .string("amd64")), ("cpus", .i(0)), ("vendor", .string("GenuineIntel")),
        ("signature", .i(0x90675)), ("family", .i(6)), ("model", .i(151)), ("stepping", .i(5)),
        ("features", .i(0xBFEBFBFF)), ("extended", .i(0x7FFAFBFF)), ("80000001", .i(0x2C100800))])
    static let gpuID = "gpu:03:00:00"
    static let gpuResource: FJSON = .dict([
        ("gpu", .string("intel")), ("vendor", .i(32902)), ("device", .i(57874)),
        ("opencl", .dict([("platform", .i(0)), ("device", .i(0)), ("compute", .string("3.0")), ("driver", .string("32.0"))]))])

    /// The "data" object of an assignment request (Unit::writeRequest)
    static func buildRequest(account: Account, slot: Slot = .cpu, cpus: Int, number: Int) -> FJSON {
        let memory = FJSON.u(ProcessInfo.processInfo.physicalMemory)
        let os: FJSON, resources: FJSON
        switch slot {
        case .cpu:
            // The CPU cores are the macOS arm64 builds.
            os = .dict([("version", .string(UIDevice.current.systemVersion)), ("type", .string("macosx")), ("memory", memory)])
            resources = .dict([("cpu", .dict([
                ("cpu", .string("arm64")), ("cpus", .i(cpus)), ("vendor", .string("Apple")),
                ("signature", .i(2171136)), ("family", .i(8)), ("model", .i(0)), ("stepping", .i(0)),
                ("features", .i(0)), ("extended", .i(0)), ("80000001", .i(0))]))])
        case .gpu:
            os = .dict([("version", .string(gpuOSVersion)), ("type", .string("win32")), ("memory", memory)])
            resources = .dict([("cpu", gpuCPU), (gpuID, gpuResource)])
        }
        return .dict([
            ("time", .string(isoNow())),
            ("wu", .i(number)),
            ("version", .string(clientVersion)),
            ("id", .string(slot.identity.requestID)),
            ("user", .string(account.user)),
            ("team", .i(account.team)),
            ("passkey", .string(account.passkey)),
            ("os", os),
            ("project", .dict([("cause", .string(account.cause)), ("beta", .bool(false))])),
            ("resources", resources)
        ])
    }

    static func post(_ url: URL, body: Data, timeout: TimeInterval = 120) async throws -> FJSON {
        logI("net", "POST \(url.absoluteString) (\(body.count) bytes)")
        return try handle(url, try await HTTP.post(url, json: body, timeout: timeout))
    }

    static func postFile(_ url: URL, file: URL, timeout: TimeInterval = 600) async throws -> FJSON {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        logI("net", "POST \(url.absoluteString) (\(size / 1024) KiB from file)")
        return try handle(url, try await HTTP.post(url, jsonFile: file, timeout: timeout))
    }

    private static func handle(_ url: URL, _ r: HTTP.Reply) throws -> FJSON {
        let host = url.host ?? "?"
        logI("net", "\(host) replied HTTP \(r.code), \(r.body.count) bytes")
        let json = try? FJSON.parse(r.body)
        guard r.code == 200, let j = json else {
            let msg = json?.path("error.message")?.string ?? json?["error"]?.string ?? String(decoding: r.body.prefix(300), as: UTF8.self)
            if r.code == 503 {
                logW("net", "\(host) is busy: \(msg)")
                throw NetError(msg: "\(host) is busy", busy: true)
            }
            throw NetError(msg: "HTTP \(r.code) from \(host)" + (msg.isEmpty ? "" : ": \(msg)"))
        }
        return j
    }

    // MARK: assign + download

    /// Requests a new WU and downloads it into work/<id>/. Returns the unit id. A request that is made again keeps its number.
    static func getWork(account: Account, slot: Slot = .cpu, cpus: Int, number: Int) async throws -> String {
        let identity = slot.identity
        identity.load()
        guard account.isSet else { throw NetError(msg: "Set your user name first (Settings > Account)") }
        let request = buildRequest(account: account, slot: slot, cpus: cpus, number: number)
        let sig = try identity.sign(request.toString())
        let unitID = Data(SHA256.hash(data: sig)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let body = FJSON.dict([("data", request), ("signature", .string(sig.base64EncodedString())),
                               ("pub-key", .string(identity.publicPEM))])
        logI("net", slot == .gpu
             ? "requesting GPU WU assignment #\(number) (Windows, Arc Pro B50, OpenCL) for user \(account.user) team \(account.team)"
             : "requesting WU assignment #\(number) for user \(account.user) team \(account.team), \(cpus) cpus")

        var assignment: FJSON?
        var lastError: Error?
        for host in assignServers.shuffled().prefix(3) {
            do { assignment = try await post(URL(string: "https://\(host)/api/assign")!, body: Data(body.toString(compact: true).utf8)); break }
            catch { lastError = error; logW("net", "assignment from \(host) failed: \(error.localizedDescription)") }
        }
        guard var a = assignment else { throw lastError ?? NetError(msg: "no assignment server reachable") }
        logD("net", "assignment: \((a.path("assignment.data") ?? .dict([])).toString(compact: true).prefix(2000))")   // the request in it has the passkey

        let coreType = a.path("assignment.data.core.type")?.string ?? "?"
        let coreURL = a.path("assignment.data.core.url")?.string ?? ""
        let coreSHA = a.path("assignment.data.core.sha256")?.string ?? ""
        let project = a.path("assignment.data.project")?.int ?? 0
        logI("net", "assigned project \(project), core \(coreType) \(coreURL) sha256 \(coreSHA), ws \(a.path("assignment.data.ws")?.string ?? "?"), deadline \(a.path("assignment.data.deadline")?.int ?? 0)s")
        let coreProblem = CoreVersions.check(type: coreType, url: coreURL, sha256: coreSHA)
        guard let ws = a.path("assignment.data.ws")?.string else { throw NetError(msg: "assignment without work server") }

        var wu = try await post(URL(string: "https://\(ws)/api/assign")!, body: Data(a.toString(compact: true).utf8), timeout: 600)
        guard let b64 = wu["data"]?.string, let wuData = Data(base64Encoded: b64) else { throw NetError(msg: "WU response without data") }
        let hash = Data(SHA256.hash(data: wuData)).base64EncodedString()
        guard hash == wu.path("wu.data.sha256")?.string else { throw NetError(msg: "WU data hash does not match") }
        wu.remove("data")
        let dir = Paths.work.appendingPathComponent(unitID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try wuData.write(to: dir.appendingPathComponent("wudata_01.dat"))
        try Data(wu.toString().utf8).write(to: dir.appendingPathComponent(unitFile))
        a = wu
        let prcg = "P\(a.path("assignment.data.project")?.int ?? 0) R\(a.path("wu.data.run")?.int ?? 0) C\(a.path("wu.data.clone")?.int ?? 0) G\(a.path("wu.data.gen")?.int ?? 0)"
        try saveState(dir, ["state": "RUN", "slot": slot.rawValue])
        logI("net", "downloaded WU \(unitID) \(prcg), \(wuData.count) bytes")
        if let why = coreProblem {
            // Return it at once so the server can give it to a client with the right core
            logW("net", "\(prcg): \(why); returning it to the server")
            do { try await dump(dir: dir); History.add(WorkUnit.load(dir), result: "returned: \(why)") }
            catch { logE("net", "returning \(prcg) failed: \(error.localizedDescription)") }
            try? FileManager.default.removeItem(at: dir)
            throw NetError(msg: "\(prcg) was returned to the server: \(why).")
        }
        return unitID
    }

    // MARK: results

    static func loadUnit(_ dir: URL) -> FJSON? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(unitFile)) else { return nil }
        return try? FJSON.parse(d)
    }
    static func state(_ dir: URL) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(stateFile)))) as? [String: Any] ?? [:]
    }
    static func saveState(_ dir: URL, _ s: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: s, options: [.prettyPrinted]).write(to: dir.appendingPathComponent(stateFile))
    }
    static func updateState(_ dir: URL, _ changes: [String: Any]) {
        var s = state(dir); for (k, v) in changes { s[k] = v }
        try? saveState(dir, s)
    }

    /// Unit::setResults
    /// Signed with the key of the identity that requested the unit.
    static func results(unit: FJSON, status: String, hash: String, identity: Identity) throws -> FJSON {
        let req = unit["request"] ?? .dict([]), asg = unit["assignment"] ?? .dict([]), wu = unit["wu"] ?? .dict([])
        let sigData = req.toString() + asg.toString() + wu.toString() + status + hash
        let sig = try identity.sign(sigData).base64EncodedString()
        var r: [(String, FJSON)] = []
        if !status.isEmpty { r.append(("status", .string(status))) }
        if !hash.isEmpty { r.append(("sha256", .string(hash))) }
        r.append(("signature", .string(sig)))
        return .dict(r)
    }

    /// Uploads wuresults_01.dat of a WU, as those of a finished one or, if its core has ended otherwise (Engine.settle), of a
    /// failed one. Returns a short credit message.
    static func upload(dir: URL) async throws -> String {
        guard var unit = loadUnit(dir) else { throw NetError(msg: "not a network WU (no unit.json); never uploaded") }
        let resultsURL = dir.appendingPathComponent("wuresults_01.dat")
        let data = try Data(contentsOf: resultsURL, options: .mappedIfSafe)
        let hash = Data(SHA256.hash(data: data)).base64EncodedString()
        unit.set("results", try results(unit: unit, status: state(dir)["failed"] == nil ? "ok" : "failed", hash: hash, identity: Slot.of(dir).identity))
        // Stream the (large) body to a file: {...unit..., "data": "<base64>"}
        var head = unit.toString(compact: true)
        head.removeLast() // closing }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(dir.lastPathComponent).json")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let h = try FileHandle(forWritingTo: tmp)
        try h.write(contentsOf: Data((head + ",\"data\":\"").utf8))
        let chunk = 3 * 1024 * 1024
        var off = 0
        while off < data.count {
            let end = min(off + chunk, data.count)
            try h.write(contentsOf: Data(data[off..<end].base64EncodedString().utf8))
            off = end
        }
        try h.write(contentsOf: Data("\"}".utf8))
        try h.close()
        defer { try? FileManager.default.removeItem(at: tmp) }

        var hosts: [String] = []
        if let ws = unit.path("assignment.data.ws")?.string { hosts.append(ws) }
        hosts += (unit.path("wu.data.cs")?.list ?? []).compactMap { $0.string }
        var lastError: Error?
        for host in hosts.prefix(4) {
            do {
                logI("net", "uploading results of \(dir.lastPathComponent) (\(data.count / 1024) KiB) to \(host)")
                let r = try await postFile(URL(string: "https://\(host)/api/results")!, file: tmp)
                logI("net", "upload response: \((r["results"] ?? .dict([])).toString(compact: true).prefix(1500))")
                let status = r.path("results.status")?.string ?? "failed"
                updateState(dir, ["state": "UPLOADED"])
                return status == "ok" ? "credited" : status
            } catch {
                lastError = error
                logW("net", "upload to \(host) failed: \(error.localizedDescription)")
            }
        }
        throw lastError ?? NetError(msg: "no server to upload to")
    }

    /// Tells the work server we can't finish this WU, so it can be reassigned (Unit::dump)
    static func dump(dir: URL) async throws {
        guard var unit = loadUnit(dir), let ws = unit.path("assignment.data.ws")?.string else { return }
        unit.set("results", try results(unit: unit, status: "dumped", hash: "", identity: Slot.of(dir).identity))
        let r = try await post(URL(string: "https://\(ws)/api/results")!, body: Data(unit.toString(compact: true).utf8))
        logI("net", "dump response: \((r["results"] ?? .dict([])).toString(compact: true).prefix(500))")
        updateState(dir, ["state": "DUMPED"])
    }
}

/// Which core packages the Folding@home servers currently assign, compared with the bundled
/// ones. The assignment is the authority: it names the exact core package (and its SHA-256)
/// the work unit must be computed with, as the desktop client downloads it.
enum CoreVersions {
    struct Seen: Codable { var url: String; var version: String; var sha256: String; var date: Date }
    static let key = "serverCores2"   // of the UserDefaults
    static func seen(_ stored: Data?) -> [String: Seen] { stored.flatMap { try? JSONDecoder().decode([String: Seen].self, from: $0) } ?? [:] }

    static func note(type: String, url: String, sha256: String) {
        guard !url.isEmpty else { return }
        var s = seen(UserDefaults.standard.data(forKey: key))
        let t = CoreInfo.normalize(type), v = CoreInfo.version(ofURL: url)
        if let old = s[t], CoreInfo.isNewer(old.version, than: v) { return }   // keep the newest seen
        s[t] = Seen(url: url, version: v, sha256: sha256, date: Date())
        UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: key)
    }

    /// nil when this build has exactly the core package the assignment names; else the reason
    static func check(type: String, url: String, sha256: String) -> String? {
        note(type: type, url: url, sha256: sha256)
        return CoreInfo.mismatch(type: type, url: url, sha256: sha256)
    }

    enum Status { case unchecked, current, newer, outdated }
    /// For Settings: whether the last assignment for this core confirms that the app has its latest version
    static func status(_ c: CoreInfo, _ seen: [String: Seen]) -> (Status, text: String) {
        guard let s = seen[c.type] else { return (.unchecked, "Not checked yet") }
        let when = s.date.formatted(date: .abbreviated, time: .shortened)
        if CoreInfo.mismatch(type: c.type, url: s.url, sha256: s.sha256) == nil { return (.current, "Up to date · checked \(when)") }
        if CoreInfo.isNewer(c.version, than: s.version) { return (.newer, "Newer than Folding@home's \(s.version) · checked \(when)") }
        return (.outdated, CoreInfo.isNewer(s.version, than: c.version) ? "Outdated · Folding@home uses \(s.version) · checked \(when)"
                                                                         : "Folding@home uses another build of \(s.version) · checked \(when)")
    }

    /// Cores the servers assigned that this build does not have at all
    static func missing(_ seen: [String: Seen]) -> [Seen] { seen.filter { CoreInfo.bundled(type: $0.key) == nil }.map { $0.value } }
}
