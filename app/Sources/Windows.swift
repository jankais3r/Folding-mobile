import os
import UIKit

/// Runs a Windows x86-64 program in the app, which is what the GPU cores are: Wine and FEX (from Madeira) in this
/// process, with MetalCL as the Windows OpenCL driver. Only in builds made with GPU_WINE=1, which carry
/// Frameworks/libfahwine.dylib (gpu/wine/fahwine.h) and the Windows libraries and programs next to the app.
///
/// iOS lets an app run code that it makes itself only while a debugger is attached, so StikDebug has to attach once
/// per launch of the app. Wine can't be taken down again, so each launch of the app runs one program.
final class Windows: ObservableObject {
    static let shared = Windows()

    static let library = Paths.frameworks.appendingPathComponent("libfahwine.dylib")

    /// StikDebug can't be opened from here: it has to start this app from its own list (StikDebugHelp).
    @Published private(set) var needsHelp = false
    @Published private(set) var used = false
    let log = Paths.logs.appendingPathComponent("wine.log")

    private let bundle = Bundle.main.bundleURL
    private let prefix = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Windows", isDirectory: true)
    private var waiting: Timer?

    private struct CProgram {   // fw_program in fahwine.h
        var runtime, nls, prefix, exe: UnsafePointer<CChar>?
        var arguments: UnsafePointer<UnsafePointer<CChar>?>?
        var log: UnsafePointer<CChar>?
    }
    private typealias Attached = @convention(c) () -> Int32
    private typealias Space = @convention(c) () -> UInt32
    private typealias MakePool = @convention(c) (Int, UnsafeMutablePointer<CChar>, Int) -> Int32
    private typealias Run = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<CChar>, Int) -> Int32
    private lazy var handle = dlopen(Self.library.path, RTLD_NOW | RTLD_LOCAL)
    private func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        handle.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: type) }
    }

    /// StikDebug has started this app, or attached to it, with a script that hands out memory.
    var attached: Bool { symbol("fw_debugger_attached", Attached.self).map { $0() != 0 } == true }
    /// A program can start at once
    var ready: Bool { !used && attached }

    // MARK: StikDebug

    /// Has StikDebug attach, if it hasn't. Calls back with nil, or with why it didn't.
    func attach(_ done: @escaping (String?) -> Void) {
        guard handle != nil else { return done("The Windows runtime did not load: \(dlerror().map { String(cString: $0) } ?? "")") }
        guard !used else { return done("Close the app and open it again from StikDebug first.") }
        if attached { needsHelp = false; return done(nil) }
        guard let script = try? Data(contentsOf: bundle.appendingPathComponent("jit.js")), let id = Bundle.main.bundleIdentifier else {
            return done("The app has no script for StikDebug")
        }
        logI("windows", "asking StikDebug for executable memory")
        let app = [URLQueryItem(name: "bundle-id", value: id), URLQueryItem(name: "pid", value: String(getpid()))]
        let scripts = [URLQueryItem(name: "script-data", value: script.base64EncodedString()),
                       URLQueryItem(name: "script-name", value: "universal.js")]   // StikDebug's own, in case the long link is the trouble
        let links = scripts.flatMap { s in ["stikdebug", "stikjit"].map { scheme -> URLComponents in
            var u = URLComponents()
            u.scheme = scheme
            u.host = "enable-jit"
            u.queryItems = app + [s]
            return u
        } }
        open(links.compactMap(\.url)) { opened in
            guard opened else {
                self.needsHelp = true
                return done("StikDebug can't be opened from here. Start this app from StikDebug.")
            }
            let deadline = Date().addingTimeInterval(180)
            self.waiting?.invalidate()
            self.waiting = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
                if self.attached { t.invalidate(); done(nil) }
                else if Date() > deadline { t.invalidate(); done("StikDebug opened but did not attach to this app within 3 minutes") }
            }
        }
    }

    /// Opens the first link that iOS has an app for. There is none if StikDebug was installed without its links;
    /// then it has to start this app from its own list, with a script assigned.
    private func open(_ links: [URL], done: @escaping (Bool) -> Void) {
        guard let url = links.first else { return done(false) }
        let known = UIApplication.shared.canOpenURL(url)
        UIApplication.shared.open(url) { opened in
            if opened { return done(true) }
            logW("windows", "no app opened \(url.scheme ?? "")://, \(url.absoluteString.count) characters; iOS \(known ? "knows" : "doesn't know") an app for it")
            self.open(Array(links.dropFirst()), done: done)
        }
    }

    // MARK: Running

    /// Runs C:\fah\`exe` and calls back on the main queue with its exit code, or with -1 and what went wrong.
    /// `files` are the files and folders of the device that C:\fah shows, by their name there.
    /// Before that it compares the GPU's software doubles with the processor's.
    func run(_ exe: String, _ arguments: [String], files: [String: URL], done: @escaping (Int32, String) -> Void) {
        guard !used, let pool = symbol("fw_make_pool", MakePool.self), let space = symbol("fw_address_space", Space.self),
              let runProgram = symbol("fw_run", Run.self) else {
            return done(-1, used ? "Each launch of the app can run one Windows program" : "The Windows runtime is incomplete")
        }
        used = true
        for l in [log, MetalCL.log] { try? FileManager.default.removeItem(at: l) }
        // Apple's GPUs don't have these. MetalCL makes them up in software, which is slow, and OpenMM does without.
        setenv("METALCL_HIDE_EXTENSIONS", "cl_khr_int64_base_atomics,cl_khr_int64_extended_atomics", 1)
        setenv("METALCL_LOG", MetalCL.log.path, 1)
        setenv("METALCL_TIMES", "1", 1)            // logs how long the GPU takes for each kernel
        setenv("MADEIRA_PROBES", "0", 1)           // no profilers
        setenv("MADEIRA_LEAN_DIAG", "1", 1)
        logI("windows", "starting \(exe) \(arguments.joined(separator: " ")), address space \(space()) GB, \(os_proc_available_memory() >> 20) MB of memory left")
        let t = Thread {
            var error = [CChar](repeating: 0, count: 512)
            var code: Int32 = -1
            do {
                // A result is worth nothing if the GPU's doubles are wrong.
                if let wrong = MetalCL.checkDoubles(millions: 200) { return DispatchQueue.main.async { done(-1, wrong) } }
                try self.install(files)
                if pool(256, &error, error.count) == 0 { code = self.launch(exe, arguments, runProgram, &error) }
            } catch let e { strlcpy(&error, "\(e.localizedDescription)", error.count) }
            let why = String(cString: error)
            DispatchQueue.main.async {
                logI("windows", "\(exe) ended with \(code) \(why)")
                done(code, why)
            }
        }
        t.name = "Windows"
        t.stackSize = 4 << 20
        t.qualityOfService = .userInitiated
        t.start()
    }

    private func launch(_ exe: String, _ arguments: [String], _ run: Run, _ error: inout [CChar]) -> Int32 {
        func c(_ s: String) -> UnsafePointer<CChar>? { UnsafePointer(strdup(s)) }   // Wine keeps them, and there is one run
        var list = arguments.map(c) + [nil]
        return list.withUnsafeMutableBufferPointer { a in
            var program = CProgram(runtime: c(bundle.path), nls: c(bundle.appendingPathComponent("nls").path), prefix: c(prefix.path),
                                   exe: c("C:\\fah\\" + exe), arguments: UnsafePointer(a.baseAddress), log: c(log.path))
            return run(&program, &error, error.count)
        }
    }

    /// Links in C:\fah. They are made for each run: the app's folder has another name after each update.
    private func install(_ files: [String: URL]) throws {
        let fm = FileManager.default
        let fah = prefix.appendingPathComponent("drive_c/fah", isDirectory: true)
        try? fm.removeItem(at: fah)   // links only: what they lead to stays
        for (name, file) in files {
            let link = fah.appendingPathComponent(name)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: link, withDestinationURL: file)
        }
    }
}
