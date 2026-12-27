import SwiftUI

/// Folds a GPU unit, on its own or next to a CPU unit (Engine), with the Windows core for Intel's GPUs (Windows).
///
/// A CPU core writes a checkpoint and exits when it has to stop, and is started again later. The GPU cores save their
/// work only every few percent, and Windows can't be started twice, so a GPU unit is paused where it is instead:
/// MetalCL keeps what the core sends to the GPU until it may go on. If iOS or the user closes the app meanwhile, the
/// unit goes on from its last checkpoint the next time.
final class GPUFolding: ObservableObject {
    static let shared = GPUFolding()

    /// Whether this app was built with GPU folding (build_ios.sh with GPU_WINE=1), going by what is in its folder
    static let supported = !CoreInfo.gpu.isEmpty
        && [Windows.library.path, MetalCL.library.path, metalCL].allSatisfy(FileManager.default.fileExists(atPath:))
    static let unsupportedText = "GPU support was not compiled into this app."

    enum State: String { case idle = "Idle", connecting = "Waiting for StikDebug", starting = "Starting", folding = "Folding" }
    enum Hold { case user, off, power, background, window, heat }

    @Published private(set) var state = State.idle
    @Published private(set) var unit: WorkUnit?
    @Published private(set) var pace = Pace()
    @Published private(set) var holds: Set<Hold> = []
    @Published private(set) var result = ""

    var active: Bool { state == .starting || state == .folding }
    var paused: Bool { !holds.isEmpty }
    /// How fast it folds now, if it does
    var speedText: String? { !active ? nil : paused ? "Paused" : state == .starting ? "Starting" : pace.speedText(steps: unit?.mdTotalSteps) }
    var stateText: String { state == .folding && paused ? "Paused" : state.rawValue }
    var holdText: String? {
        holds.contains(.user) ? nil
            : holds.contains(.off) ? "Paused: the GPU is off in Settings"
            : holds.contains(.power) ? "Paused until the device charges"
            : holds.contains(.heat) ? "Paused while the device cools down" : nil
    }

    private var engine: Engine { Engine.shared }
    private var coreLog = CoreLog(CoreLog.gpu)
    private var otherLogs: [CoreLog] = []   // only for the Logs page
    private var copied = Date.distantPast

    // MARK: Start and end

    /// GPU work fails if iOS refuses it to an app in the background, so the unit is paused before the notification that the
    /// app leaves the screen returns. Background then finds out whether it may go on. Once it knows, the unit isn't paused.
    func watchBackground() {
        let c = NotificationCenter.default
        c.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            if self.active && !Background.shared.foldsOn { self.hold(.background, true) }
        }
        c.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in self.hold(.background, false) }
    }

    func start(_ u: WorkUnit) {
        guard state == .idle, engine.foldsOnGPU else { return }
        guard case .success(let core) = u.core, let folder = core.folder else {
            result = "\(u.prcg) can't run: \(u.coreProblem ?? "its core is not in this app")"
            return
        }
        unit = u
        result = ""
        state = .connecting
        Windows.shared.attach { why in
            if let why = why {
                logW("gpu", why)
                self.state = .idle
                self.unit = nil
                self.result = why
            } else {
                self.run(u, core, folder)
            }
        }
    }

    private func run(_ u: WorkUnit, _ core: CoreInfo, _ folder: String) {
        u.rotateLog()
        try? FileManager.default.removeItem(at: u.dir.appendingPathComponent("wudata_01.lock"))   // left if the app was closed
        coreLog = CoreLog(CoreLog.gpu)
        otherLogs = [CoreLog(CoreLog.wine), CoreLog(CoreLog.openCL), CoreLog(CoreLog.openMM, after: u.dir.appendingPathComponent("01/science.log"))]
        pace = Pace(from: u.progress)
        reported = nil
        state = .starting
        holds = UIApplication.shared.applicationState == .background ? [.background] : []   // StikDebug is on the screen
        if !engine.foldsOnGPU { holds.insert(.off) }
        if engine.cooling { holds.insert(.heat) }
        engine.gpuStarted()
        applyLimit()
        var files = core.files
        files[folder + "/" + u.id] = u.dir   // the core works in a folder next to it
        logI("gpu", "folding \(u.id) (\(u.prcg)) with core \(core.name) \(core.version), GPU limit \(limit)%")
        // Not -gpu-vendor: with it the core wants an OpenCL platform of that vendor's name.
        let arguments = ["-dir", u.id, "-suffix", "01", "-version", FahNet.clientVersion, "-checkpoint", "5",
                         "-opencl-platform", "0", "-opencl-device", "0", "-gpu", "0"]
        Windows.shared.run("\(folder)\\FahCore_\(core.name).exe", arguments, files: files) { code, why in
            self.ended(code, why)
        }
    }

    private func ended(_ code: Int32, _ why: String) {
        update(0)
        copyLogs()
        let u = unit
        if code == 100, let u, u.finished {
            result = "\(u.prcg) is finished"
        } else {
            let back = u?.isNetwork == true && Engine.hopeless.contains(code)
            result = why.isEmpty ? "The core ended: \(CoreBridge.describe(code)) (\(code)). " + (back ? "The unit goes back to the server." : "Close the app and open it again from StikDebug to go on.") : why
        }
        logI("gpu", "core ended with \(code) \(CoreBridge.describe(code)): \(result)")
        if code != 100 { logFailures() }
        state = .idle
        unit = nil
        holds = []
        applyLimit()
        engine.gpuEnded(u, code)
    }

    /// Why the GPU's work failed, if it did. MetalCL's own log is a new one for each launch of the app, and this one isn't.
    private func logFailures() {
        guard let text = try? String(contentsOf: MetalCL.log, encoding: .utf8) else { return }
        let failed = text.split(whereSeparator: \.isNewline).filter { $0.contains("command buffer failed") }
        for line in failed.prefix(3) { logW("gpu", String(line.prefix(600))) }
        if failed.isEmpty { logI("gpu", "MetalCL reports no failed work") } else if failed.count > 3 { logW("gpu", "\(failed.count) such failures in all") }
    }

    // MARK: Pause and power

    func hold(_ h: Hold, _ on: Bool) {
        guard active, on != holds.contains(h) else { return }
        if on { holds.insert(h) } else { holds.remove(h) }
        logI("gpu", (on ? "paused" : paused ? "still paused" : "going on") + " (\(h): \(on ? "on" : "off"))")
        applyLimit(wait: h == .background)
        engine.applyIdleTimer()
    }

    static let metalCL = Paths.frameworks.appendingPathComponent("MetalCL.framework/MetalCL").path
    private static let library = dlopen(metalCL, RTLD_NOW)
    private static let setLimit = library.flatMap { dlsym($0, "mcl_set_limit") }.map { unsafeBitCast($0, to: (@convention(c) (Int32) -> Int32).self) }
    private static let countRefused = library.flatMap { dlsym($0, "mcl_refused") }.map { unsafeBitCast($0, to: (@convention(c) () -> Int32).self) }
    private static let countCommands = library.flatMap { dlsym($0, "mcl_commands") }.map { unsafeBitCast($0, to: (@convention(c) () -> Double).self) }
    /// What the GPU has done so far. A unit does the same in every step, so this shows its speed within seconds.
    static var commands: Double { countCommands?() ?? 0 }
    private static let countSteps = library.flatMap { dlsym($0, "mcl_steps") }.map { unsafeBitCast($0, to: (@convention(c) () -> Double).self) }
    private static var steps: Double { countSteps?() ?? 0 }
    private var reported: (step: Int64, steps: Double)?   // what the core has reported last, and the GPU's steps when it did
    private var refused: Int32 = 0
    private var applied = 100

    /// iOS refused some of the unit's work because the app was in the background. The core has noticed, since MetalCL
    /// lets nothing pass after that, and MetalCL has stopped, so that the core's next try waits until the GPU may go on.
    private func checkRefused() {
        guard let n = Self.countRefused?(), n != refused else { return }
        refused = n
        logW("gpu", "iOS refused the unit's GPU work; the core goes on from its last checkpoint")
        if Background.shared.away { Background.shared.refuse("the unit's work was refused") }
        applyLimit()
    }
    private let limiter = DispatchQueue(label: "gpu.limit", qos: .userInitiated)

    /// Pausing takes until the GPU is done with what it has, some milliseconds.
    private func applyLimit(wait: Bool = false) {
        applied = limit
        let percent = Int32(paused ? 0 : applied)
        let set = { if Self.setLimit?(percent) != 0 { logW("gpu", "limit \(percent)%: \(Self.setLimit == nil ? "MetalCL has no limit" : "the GPU was still busy after 2 seconds")") } }
        if wait { limiter.sync(execute: set) } else { limiter.async(execute: set) }
    }

    private var cap = 100   // 5% lower each time the device gets hot (Engine.checkHeat)

    /// The share of the time that the GPU may work now
    var limit: Int { min(engine.gpuPowerSetting, cap) }

    func slowDown() { cap = max(Engine.minPower, limit - Engine.powerStep) }
    func settingsChanged() {
        cap = 100
        logI("gpu", "GPU folding utilization set to \(engine.gpuPowerSetting)%")
        if active { applyLimit() }
    }

    // MARK: Progress

    /// Every two seconds, from Engine
    func tick(_ dt: Double) {
        guard active else { return }
        checkRefused()
        if limit != applied { applyLimit() }
        update(dt)
        if -copied.timeIntervalSinceNow > 30 { copyLogs() }
    }

    private func update(_ dt: Double) {
        guard let dir = unit?.dir else { return }
        var u = WorkUnit.load(dir)
        let log = dir.appendingPathComponent("logfile_01.txt")
        countSteps(&u)
        unit = u
        coreLog.copy(log)
        for (i, file) in [Windows.shared.log, MetalCL.log, dir.appendingPathComponent("01/science.log")].enumerated() where i < otherLogs.count { otherLogs[i].copy(file) }
        if state == .starting {
            // It has read the unit, tested the GPU and compiled its kernels once it reports a step.
            guard u.mdStep != nil, FileManager.default.fileExists(atPath: log.path) else { return }
            state = .folding
            pace = Pace(from: u.progress)
        }
        pace.update(u.progress, ran: paused ? 0 : dt, finished: u.finished)
    }

    /// The core reports its step every percent, which takes minutes. MetalCL counts those that the GPU does in between.
    private func countSteps(_ u: inout WorkUnit) {
        guard let step = u.mdStep, let last = u.mdLast else { return }
        let now = Self.steps
        if step != reported?.step { reported = (step, now) }
        if let r = reported, now > r.steps { u.setStep(min(step + Int64(now - r.steps), last), live: true) }
    }

    /// The core's own logs, next to the others in Documents/logs
    private func copyLogs() {
        copied = Date()
        guard let dir = unit?.dir else { return }
        for (from, to) in [("logfile_01.txt", "core.log"), ("01/science.log", "core-science.log")] {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(from)) else { continue }
            try? data.write(to: Paths.logs.appendingPathComponent(to), options: .atomic)
        }
    }
}
