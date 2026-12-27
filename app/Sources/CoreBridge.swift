import Foundation
import Darwin

/// A core bundled with the app (cores.json, written by tools/collect_cores.py at build time; for GPU cores
/// gpucores.json, by gpu/wine/list_cores.py).
/// `url` and `sha256` identify the exact core package an assignment must name
/// (assignment.data.core.url / .sha256), as the desktop client downloads and verifies it.
struct CoreInfo: Codable, Equatable {
    let type: String      // "0xa8"
    let name: String      // "a8"
    let version: String   // "0.0.12"
    let url: String       // official package URL (.tar.bz2 or .fah)
    let sha256: String    // of the package ("" if unknown)
    var dylib: String? = nil     // CPU cores: "libFahCore_a8.dylib"
    var entry: UInt? = nil       // and the offset of main() in it
    var windows: Package? = nil  // the same core for Windows, for Verification
    var folder: String? = nil    // GPU cores: "core28-8.3.1" in gpucores/
    struct Package: Codable, Equatable { let url: String, sha256: String }

    /// The cores in this build
    static let cpu = list("cores"), gpu = list("gpucores")
    static func bundled(type: String) -> CoreInfo? { (cpu + gpu).first { $0.type == normalize(type) } }
    static func text(_ cores: [CoreInfo]) -> String { cores.isEmpty ? "none" : cores.map { "\($0.name) \($0.version)" }.joined(separator: ", ") }
    private static func list(_ file: String) -> [CoreInfo] {
        guard let url = Bundle.main.url(forResource: file, withExtension: "json"),
              let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode([CoreInfo].self, from: d) else { return [] }
        return c
    }

    /// A GPU core's files, by their name in Windows' C:\fah
    var files: [String: URL] {
        guard let folder = folder else { return [:] }
        let from = Bundle.main.bundleURL.appendingPathComponent("gpucores/" + folder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: from.path)) ?? []
        return Dictionary(uniqueKeysWithValues: names.map { (folder + "/" + $0, from.appendingPathComponent($0)) })
    }

    static func normalize(_ type: String) -> String {
        let t = type.lowercased()
        return t.hasPrefix("0x") ? t : "0x" + t
    }
    /// The version in a core package URL: ".../fahcore-a8-osx-64bit-aarch64-0.0.12.tar.bz2" or
    /// ".../0xa9-0.0.12/Core_a9.fah" -> "0.0.12"
    static func version(ofURL url: String) -> String {
        let r = url.range(of: #"\d+\.\d+\.\d+"#, options: [.regularExpression, .backwards])
        return r.map { String(url[$0]) } ?? ""
    }
    /// URL without scheme and host (cores. and cores2.foldingathome.org serve the same files)
    static func path(ofURL url: String) -> String { URL(string: url)?.path ?? url }
    static func parts(_ v: String) -> [Int] { v.split(separator: ".").map { Int($0) ?? 0 } }
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// nil when this build has exactly the core package an assignment names, else why not
    static func mismatch(type: String, url: String, sha256: String) -> String? {
        let t = normalize(type), name = String(t.dropFirst(2)), ver = version(ofURL: url)
        guard let mine = bundled(type: t) else {
            return "it needs core \(name)\(ver.isEmpty ? "" : " " + ver), which this build does not include"
        }
        if url.isEmpty && sha256.isEmpty { return "the assignment names no core package" }
        let sameSHA = !sha256.isEmpty && !mine.sha256.isEmpty && sha256.lowercased() == mine.sha256.lowercased()
        if sameSHA { return nil }
        if !ver.isEmpty && ver != mine.version {
            return isNewer(ver, than: mine.version)
                ? "the server now uses \(name) \(ver) and this build has the older \(mine.version)"
                : "it names \(name) \(ver), but this build has \(mine.version)"
        }
        if !sha256.isEmpty && !mine.sha256.isEmpty {
            return "its \(name) \(ver) package (\(path(ofURL: url))) differs from the bundled one (checksum)"
        }
        // no checksum to compare: the same version from the same place is accepted
        return path(ofURL: url) == path(ofURL: mine.url) || ver == mine.version ? nil
            : "it names \(path(ofURL: url)), but this build has \(mine.name) \(mine.version)"
    }
}

/// Runs Folding@home cores (a8, a9, ...) *inside the app process*.
///
/// iOS apps cannot launch executables, so the build converts each macOS FahCore_xx executable
/// into a dylib (Frameworks/libFahCore_xx.dylib) whose libSystem dependency points at the shim,
/// Frameworks/fahshim.framework. The shim re-exports libSystem but turns the core's exit()
/// into a return to fahshim_run(), records its signal handlers (so "stop" = call its SIGINT
/// handler, which checkpoints and exits cleanly) and provides the few macOS-only APIs.
final class CoreBridge {
    static let shared = CoreBridge()

    /// FahCore exit codes (fah-client-bastet src/fah/client/ExitCode.h)
    static func describe(_ code: Int32) -> String {
        switch code {
        case 0: return "FAILED_1"
        case 1: return "FAILED_2"
        case 97: return "SMP_MISMATCH"
        case 98: return "CORE_RESTART"
        case 99: return "CORE_STARTUP_ERROR"
        case 100: return "FINISHED_UNIT"
        case 101: return "SPECIAL_EXIT"
        case 102: return "INTERRUPTED"
        case 103: return "CLIENT_DIED"
        case 110: return "CORE_OUTDATED"
        case 111: return "BAD_FILE_FORMAT"
        case 112: return "BAD_FRAME_CHECKSUM"
        case 113: return "BAD_CORE_FILES"
        case 114: return "BAD_WORK_UNIT"
        case 115: return "BAD_ARGUMENTS"
        case 116: return "MISSING_WORK_FILES"
        case 117: return "FILE_IO_ERROR"
        case 118: return "BAD_WORK_CHECKSUM"
        case 119: return "MALLOC_ERROR"
        case 120: return "CORE_IS_ABSENT"
        case 121: return "UNKNOWN_ERROR"
        case 122: return "UNSTABLE_MACHINE"
        case 123: return "EARLY_UNIT_END"
        case 127: return "WU_STALLED"
        case 134: return "ABORTED (core called abort)"
        case 255: return "FAILED_3"
        case -1: return "LOAD_ERROR"
        default: return "UNKNOWN(\(code))"
        }
    }

    private typealias RunFn = @convention(c) (UnsafePointer<CChar>, UInt, UnsafePointer<CChar>, Int32,
                                              UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
                                              UnsafeMutablePointer<CChar>, Int) -> Int32
    private typealias IntFn = @convention(c) () -> Int32
    private typealias LogCB = @convention(c) (Int32, UnsafePointer<CChar>?) -> Void
    private typealias SetLogFn = @convention(c) (LogCB) -> Void
    private typealias Int32Fn = @convention(c) (Int32) -> Void
    private var cpuLimitFn: Int32Fn?, pauseFn: Int32Fn?, fixedFn: Int32Fn?, sparingFn: Int32Fn?
    private var stepFn: (@convention(c) () -> UInt32)?

    private var runFn: RunFn?
    private var interruptFn: IntFn?
    private var runningFn: IntFn?
    private(set) var loadError: String?
    private(set) var runsThisProcess = 0
    private let lock = NSLock()
    private var thread: Thread?

    /// In Frameworks. Each core is loaded once; the shim resets its globals and reruns its static
    /// initializers before every run, so it can be started any number of times per launch.
    static let shimName = "fahshim.framework/fahshim"

    private func loadShim(_ shim: URL) -> Bool {
        guard let h = dlopen(shim.path, RTLD_NOW) else {
            loadError = "dlopen(\(shim.path)) failed: \(String(cString: dlerror()))"
            logE("core", loadError!)
            return false
        }
        guard let r = dlsym(h, "fahshim_run"), let i = dlsym(h, "fahshim_interrupt"),
              let ir = dlsym(h, "fahshim_is_running"), let sl = dlsym(h, "fahshim_set_log") else {
            loadError = "the shim is missing symbols"
            logE("core", loadError!)
            return false
        }
        runFn = unsafeBitCast(r, to: RunFn.self)
        interruptFn = unsafeBitCast(i, to: IntFn.self)
        runningFn = unsafeBitCast(ir, to: IntFn.self)
        let cb: LogCB = { level, msg in
            let text = msg.map { String(cString: $0) } ?? ""
            let lvl: Log.Level = level <= 0 ? .debug : level == 1 ? .info : level == 2 ? .warning : .error
            Log.shared.log(lvl, "shim", text)
        }
        unsafeBitCast(sl, to: SetLogFn.self)(cb)
        cpuLimitFn = dlsym(h, "fahshim_set_cpu_limit").map { unsafeBitCast($0, to: Int32Fn.self) }
        pauseFn = dlsym(h, "fahshim_pause").map { unsafeBitCast($0, to: Int32Fn.self) }
        fixedFn = dlsym(h, "fahshim_set_fixed").map { unsafeBitCast($0, to: Int32Fn.self) }
        sparingFn = dlsym(h, "fahshim_set_sparing").map { unsafeBitCast($0, to: Int32Fn.self) }
        stepFn = dlsym(h, "fahshim_step").map { unsafeBitCast($0, to: (@convention(c) () -> UInt32).self) }
        loadError = nil
        logI("core", "shim loaded from \(shim.lastPathComponent); cores: \(CoreInfo.text(CoreInfo.cpu))")
        return true
    }

    var isRunning: Bool { (runningFn?() ?? 0) != 0 }

    /// CPU limit: the shim lets the core's threads run for this share of the time and keeps
    /// them suspended for the rest (200 ms cycle).
    func setCpuLimit(_ percent: Int) { cpuLimitFn?(Int32(percent)) }
    /// Suspends / resumes the running core in place (no checkpoint, no restart).
    func pause(_ on: Bool) { pauseFn?(on ? 1 : 0) }

    /// The step that the running core is at, which counts on from the unit's earlier generations; 0 if not known (yet)
    var step: Int64 { Int64(stepFn?() ?? 0) }

    /// Starts the core on a dedicated thread with a large stack. `completion` runs on the main
    /// queue with the core's exit code.
    /// `besideGPU`: it shares the device with a GPU unit. Its threads then get a fixed priority, without which iOS keeps them
    /// off the performance cores, and they sleep instead of spinning while they wait for each other.
    func start(core info: CoreInfo, workRoot: URL, unitID: String, threads: Int, cpuLimit: Int, besideGPU: Bool,
               completion: @escaping (Int32) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard thread == nil else { logW("core", "start ignored: core already running"); return }
        let runNo = runsThisProcess + 1
        guard runFn != nil || loadShim(Paths.frameworks.appendingPathComponent(CoreBridge.shimName)) else { DispatchQueue.main.async { completion(-1) }; return }
        guard let dylib = info.dylib, let entry = info.entry, entry != 0 else {
            logE("core", "\(info.name): library or entry offset missing from cores.json")
            DispatchQueue.main.async { completion(-1) }
            return
        }
        pauseFn?(0)
        cpuLimitFn?(Int32(cpuLimit))
        fixedFn?(besideGPU ? 1 : 0)
        sparingFn?(besideGPU ? 1 : 0)
        let args = ["FahCore_\(info.name)", "-dir", unitID, "-suffix", "01", "-version", FahNet.clientVersion,
                    "-lifeline", String(getpid()), "-np", String(threads)]
        runsThisProcess = runNo
        logI("core", "starting core \(info.name) \(info.version), run #\(runNo) in \(workRoot.path): \(args.joined(separator: " "))")
        let core = Paths.frameworks.appendingPathComponent(dylib).path, cwd = workRoot.path
        let t = Thread { [weak self] in
            var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            cargs.append(nil)
            var err = [CChar](repeating: 0, count: 1024)
            let t0 = Date()
            let rc = cargs.withUnsafeMutableBufferPointer { argv -> Int32 in
                err.withUnsafeMutableBufferPointer { e in
                    self?.runFn?(core, entry, cwd, Int32(args.count), argv.baseAddress!, e.baseAddress!, e.count) ?? -1
                }
            }
            for p in cargs { free(p) }
            let msg = String(cString: err)
            let dt = Int(Date().timeIntervalSince(t0))
            if rc == -1 { logE("core", "core failed to load: \(msg)") }
            logI("core", "core run #\(runNo) ended with \(rc) \(CoreBridge.describe(rc)) after \(dt)s")
            self?.lock.lock(); self?.thread = nil; self?.lock.unlock()
            DispatchQueue.main.async { completion(rc) }
        }
        t.name = "FahCore_\(info.name)"
        t.stackSize = 16 << 20
        // High QoS makes the scheduler place the core's threads (which inherit it) on the
        // performance cores first; efficiency cores only get the threads beyond those.
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    /// Asks the core to checkpoint and exit (like Ctrl-C for the desktop core).
    func interrupt(reason: String) {
        guard isRunning, let f = interruptFn else { return }
        logI("core", "interrupting core: \(reason)")
        let rc = f()
        if rc != 0 { logW("core", "core has no SIGINT handler yet (rc \(rc)); will retry") }
    }
}
