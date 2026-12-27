import Foundation

/// A work unit directory as the desktop client lays it out: work/<id>/{wudata_01.dat,
/// wuinfo_01.dat, logfile_01.txt, 01/...}
struct WorkUnit: Identifiable, Equatable {
    let id: String
    let dir: URL
    var slot = FahNet.Slot.cpu // what it is for
    var project: Int?, run: Int?, clone: Int?, gen: Int?
    var stepsDone: UInt32 = 0
    var stepsTotal: UInt32 = 0
    var lastLogLine = ""
    var finished = false       // wuresults_01.dat present
    var hasCheckpoint = false  // 01/state.cpt present
    var hasData = false        // wudata_01.dat present
    var isNetwork = false      // assigned by the F@H servers to this app (unit.json present)
    var netState = ""          // RUN / UPLOADED / DUMPED (mobile.json)
    var failed: String?        // why, if its results are those of a failure (mobile.json)
    var deadline: Date?
    var mdFirst: Int64?        // "Steps: first=... total=..." from the core log
    var mdLast: Int64?
    var saved: Double?         // GPU: how much of it is in the core's checkpoint, and how much more the next one will have
    var savesEvery: Double?
    var mdStep: Int64?         // newest step: of the running core, in 01/md.log, or in a GPU core's "Completed" line
    var coreType: String?      // "0xa8" (assignment, or the core log of an imported unit)
    var coreURL: String?       // core package the assignment names (network units)
    var coreSHA: String?
    var terms: Terms?          // network units
    var completed: Date?

    /// What the assignment says about the points
    struct Terms: Equatable {
        let credit: Double, requested: Date, timeout: Double, deadline: Double   // seconds
        let bonus: Bool        // for returning it early, only with a passkey

        /// fah-client-bastet's Unit::getCreditEstimate
        func points(at end: Date) -> Double {
            let took = end.timeIntervalSince(requested)
            return bonus && took > 0 && took < timeout ? credit * max(1, (0.75 * deadline / took).squareRoot()) : credit
        }
    }
    /// If it goes on at this pace
    func points(_ pace: Pace) -> Double? { pace.left.flatMap { terms?.points(at: Date(timeIntervalSinceNow: $0)) } }
    func pointsPerDay(_ pace: Pace) -> Double? { points(pace).map { $0 * pace.perSecond * 86400 } }

    /// The step that a CPU core stopped at, and wrote its checkpoint of. How often md.log gets one is up to the
    /// project: for some it is every 1%.
    static let stepFile = "step.txt"
    func saveStep() { if let s = mdStep { try? Data("\(s)".utf8).write(to: dir.appendingPathComponent(WorkUnit.stepFile)) } }
    mutating func setStep(_ s: Int64, live: Bool) { if let f = mdFirst, let l = mdLast, s > f, s <= l { mdStep = s; stepIsLive = live } }
    private var stepIsLive = false   // from the running core

    /// wuinfo_01.dat only counts whole percent; md.log gives the actual MD step.
    var coarseProgress: Double { stepsTotal > 0 ? Double(stepsDone) / Double(stepsTotal) : 0 }
    var fineProgress: Double? {
        guard let f = mdFirst, let l = mdLast, let s = mdStep, l > f, s >= f, s <= l else { return nil }
        let p = Double(s - f) / Double(l - f)
        if slot == .gpu { return p }
        // ignore a stale md.log (e.g. from before a restart) that disagrees with wuinfo
        return stepIsLive || abs(p - coarseProgress) <= 0.02 || stepsTotal == 0 ? p : nil
    }
    private var shown: Double?   // the running unit's, see at()
    /// As far as the unit is now
    func at(_ pace: Pace) -> WorkUnit { var u = self; u.shown = pace.progress; return u }
    var progress: Double { finished ? 1 : shown ?? (slot == .gpu ? fineProgress ?? coarseProgress : max(fineProgress ?? coarseProgress, coarseProgress)) }
    var mdTotalSteps: Int64? { mdFirst.flatMap { f in mdLast.map { $0 - f } } }
    var stepsText: String { stepsText(at: progress) }
    func stepsText(at p: Double) -> String {
        if let t = mdTotalSteps, t > 0 {
            let done = Int64((p * Double(t)).rounded())
            return "\(done.formatted()) / \(t.formatted()) steps"
        }
        return "\(stepsDone) / \(stepsTotal) %"
    }
    /// "Saved at 80% · next at 85%"
    var savedText: String? {
        func percent(_ x: Double) -> String { String(format: "%.4g%%", min(x, 1) * 100) }
        return saved.map { s in "Saved at " + percent(s) + (savesEvery.map { " · next at " + percent(s + $0) } ?? "") }
    }
    var prcg: String {
        guard let p = project else { return "Project ?" }
        return "P\(p) R\(run ?? 0) C\(clone ?? 0) G\(gen ?? 0)"
    }

    static func scan() -> [WorkUnit] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: Paths.work, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return dirs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { WorkUnit.load($0) }
            .sorted { $0.id < $1.id }
    }

    static func load(_ dir: URL) -> WorkUnit {
        var u = WorkUnit(id: dir.lastPathComponent, dir: dir)
        u.refresh()
        return u
    }

    /// The core that a unit is for, "0x28" or "0xa8", from the head of its data (1000 and the type, big-endian)
    private static func coreType(of data: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: data) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 8), d.count == 8 else { return nil }
        let n = d.withUnsafeBytes { p in [0, 4].map { UInt32(bigEndian: p.loadUnaligned(fromByteOffset: $0, as: UInt32.self)) } }
        return n[0] == 1000 && n[1] < 256 ? "0x" + String(n[1], radix: 16) : nil
    }

    /// Of a unit that wasn't assigned to this app
    private var ownSlot: FahNet.Slot { coreType?.hasPrefix("0x2") == true ? .gpu : .cpu }

    mutating func refresh() {
        let fm = FileManager.default
        hasData = fm.fileExists(atPath: dir.appendingPathComponent("wudata_01.dat").path)
        finished = fm.fileExists(atPath: dir.appendingPathComponent("wuresults_01.dat").path)
        completed = finished ? (try? fm.attributesOfItem(atPath: dir.appendingPathComponent("wuresults_01.dat").path)[.modificationDate]) as? Date : nil
        isNetwork = fm.fileExists(atPath: dir.appendingPathComponent(FahNet.unitFile).path)
        if isNetwork {
            let st = FahNet.state(dir)
            slot = FahNet.Slot.of(dir)
            netState = st["state"] as? String ?? ""
            failed = st["failed"] as? String
            if let unit = FahNet.loadUnit(dir) {
                coreType = unit.path("assignment.data.core.type")?.string
                coreURL = unit.path("assignment.data.core.url")?.string
                coreSHA = unit.path("assignment.data.core.sha256")?.string
                project = unit.path("assignment.data.project")?.int
                run = unit.path("wu.data.run")?.int; clone = unit.path("wu.data.clone")?.int; gen = unit.path("wu.data.gen")?.int
                if let t = unit.path("assignment.data.time")?.string, let d = ISO8601DateFormatter().date(from: t),
                   let secs = unit.path("assignment.data.deadline")?.int {
                    deadline = d.addingTimeInterval(Double(secs))
                    if let credit = unit.path("assignment.data.credit")?.int {
                        terms = Terms(credit: Double(credit), requested: unit.path("request.data.time")?.string.flatMap { ISO8601DateFormatter().date(from: $0) } ?? d,
                                      timeout: Double(unit.path("assignment.data.timeout")?.int ?? 0), deadline: Double(secs),
                                      bonus: unit.path("request.data.passkey")?.string?.isEmpty == false)
                    }
                }
            }
        } else if hasData {
            coreType = WorkUnit.coreType(of: dir.appendingPathComponent("wudata_01.dat")) ?? coreType
            slot = ownSlot
        }
        hasCheckpoint = ["01/state.cpt", "01/checkpt.crc"].contains { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }   // CPU, GPU
        // wuinfo_01.dat: u32 type, 80 reserved bytes, u32 total, u32 done (Unit::readInfo)
        if let d = try? Data(contentsOf: dir.appendingPathComponent("wuinfo_01.dat")), d.count >= 92 {
            stepsTotal = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 84, as: UInt32.self) }
            stepsDone = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 88, as: UInt32.self) }
        }
        let logURL = dir.appendingPathComponent("logfile_01.txt")
        if let text = WorkUnit.tail(logURL, bytes: 64 * 1024) ?? WorkUnit.newestRotatedLog(dir) {
            if let r = text.range(of: #"Project: (\d+) \(Run (\d+), Clone (\d+), Gen (\d+)\)"#, options: .regularExpression) {
                let nums = text[r].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                if nums.count == 4 { project = nums[0]; run = nums[1]; clone = nums[2]; gen = nums[3] }
            }
            lastLogLine = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""   // "\r\n" is one Character
            if coreType == nil, let r = text.range(of: #"Type: 0x[0-9a-fA-F]+"#, options: .regularExpression) {
                coreType = String(text[r].dropFirst(6))
            }
            if !isNetwork { slot = ownSlot }
            if slot == .gpu {
                if let r = WorkUnit.last(#"Completed \d+ out of \d+ steps"#, in: text) {
                    let nums = r.split(separator: " ").compactMap { Int64($0) }
                    if nums.count == 2 { mdFirst = 0; mdLast = nums[1]; mdStep = nums[0] }
                }
                if let all = mdLast, all > 0 {   // a core starts at its checkpoint
                    func number(_ r: Substring?) -> Double? { r?.split { !$0.isNumber }.first.flatMap { Double($0) }.map { $0 / Double(all) } }
                    saved = number(WorkUnit.last(#"Checkpoint completed at step \d+"#, in: text) ?? text.range(of: #"Completed \d+ out of"#, options: .regularExpression).map { text[$0] })
                    savesEvery = number(WorkUnit.last(#"Checkpoint write interval: \d+ steps"#, in: text))
                }
                return
            }
            if let r = WorkUnit.last(#"Steps: first=(-?\d+) total=(-?\d+)"#, in: text) {
                // the core prints these as 32-bit signed numbers: steps past 2^31 come out negative
                let nums = r.split(whereSeparator: { !$0.isNumber && $0 != "-" }).compactMap { Int64($0) }
                    .map { $0 < 0 ? $0 + 4_294_967_296 : $0 }
                if nums.count == 2 { mdFirst = nums[0]; mdLast = nums[1] }
            }
        }
        if mdFirst != nil, let md = WorkUnit.tail(dir.appendingPathComponent("01/md.log"), bytes: 16 * 1024),
           let r = WorkUnit.last(#"Step\s+Time\s*\n\s*\d+"#, in: md) {
            mdStep = r.split(whereSeparator: { !$0.isNumber }).last.flatMap { Int64($0) }
        }
        if let t = try? String(contentsOf: dir.appendingPathComponent(WorkUnit.stepFile), encoding: .utf8), let s = Int64(t), s > mdStep ?? 0 { setStep(s, live: false) }
    }

    /// The bundled core this unit runs with, or why it can't run in this build. Network units
    /// need exactly the core package their assignment names; imported units without a
    /// record of their core are taken as a8, or as for the newest GPU core.
    var core: Result<CoreInfo, CoreMismatch> {
        let type = coreType ?? (slot == .gpu ? CoreInfo.gpu.last?.type ?? "0x28" : "0xa8")
        guard let c = CoreInfo.bundled(type: type) else {
            return .failure(CoreMismatch(text: "it needs core \(CoreInfo.normalize(type).dropFirst(2)), which this build does not include"))
        }
        if isNetwork, let why = CoreInfo.mismatch(type: type, url: coreURL ?? "", sha256: coreSHA ?? "") {
            return .failure(CoreMismatch(text: why))
        }
        return .success(c)
    }
    /// "a9 0.0.12"
    var coreName: String {
        if let coreURL { return "\(CoreInfo.normalize(coreType ?? "?").replacingOccurrences(of: "0x", with: "")) \(CoreInfo.version(ofURL: coreURL))" }
        guard case .success(let c) = core else { return coreType ?? "Unknown" }
        return "\(c.name) \(c.version)" + (coreType == nil ? " (assumed)" : "")
    }
    struct CoreMismatch: Error { let text: String }
    var coreProblem: String? { if case .failure(let e) = core { return e.text }; return nil }

    /// When it is done at this speed
    func end(_ pace: Pace) -> Date? { finished ? nil : pace.left.map { Date(timeIntervalSinceNow: $0) } }
    /// Too late for the server to want it
    var expired: Bool { !finished && deadline.map { $0 < Date() } == true }
    func isLate(_ pace: Pace) -> Bool { if let d = deadline, let end = end(pace) { return end > d }; return false }

    /// Has results that the server is waiting for
    var canUpload: Bool { isNetwork && finished && netState != "UPLOADED" && !needsCheck }
    /// Has results that a PC has to calculate too before they may be submitted, as the first ones of its core
    var needsCheck: Bool { isNetwork && finished && failed == nil && netState != "UPLOADED" && Verification.passed(coreName) == nil }

    /// The last match (String.range(of:) has no backwards search for regular expressions)
    private static func last(_ pattern: String, in text: String) -> Substring? {
        guard let e = try? NSRegularExpression(pattern: pattern),
              let m = e.matches(in: text, range: NSRange(text.startIndex..., in: text)).last else { return nil }
        return Range(m.range, in: text).map { text[$0] }
    }

    static func newestRotatedLog(_ dir: URL) -> String? {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("logfile_01") }.sorted()
        return files.last.flatMap { tail(dir.appendingPathComponent($0), bytes: 64 * 1024) }
    }

    static func tail(_ url: URL, bytes: Int) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? h.seek(toOffset: start)
        guard let d = try? h.readToEnd() else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// Keeps the previous core log as logfile_01-<timestamp>.txt, as the desktop client does
    func rotateLog() {
        let fm = FileManager.default
        let log = dir.appendingPathComponent("logfile_01.txt")
        guard fm.fileExists(atPath: log.path) else { return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dst = dir.appendingPathComponent("logfile_01-\(f.string(from: Date())).txt")
        try? fm.moveItem(at: log, to: dst)
    }
}
