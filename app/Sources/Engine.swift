import Foundation
import UIKit
import BackgroundTasks

/// The client logic (a small subset of fah-client-bastet's Units/Unit/Core): keeps the work
/// directory, picks a WU, runs the core while the device is allowed to fold, follows progress
/// through wuinfo_01.dat and logfile_01.txt, pauses it when the device is hot, and stops it with
/// a checkpoint when the charger is gone or the app leaves the screen. Only units that
/// Folding@home assigned to this app are uploaded.
/// This is the CPU's side, with what both share: units, settings, power and heat. GPU units are GPUFolding's.
final class Engine: ObservableObject {
    static let shared = Engine()
    static let bgTaskID = "org.foldingathome.mobile.fold"

    enum CoreState: String { case idle = "Idle", starting = "Starting", running = "Folding", stopping = "Stopping" }

    @Published var units: [WorkUnit] = []
    @Published var coreState: CoreState = .idle
    @Published var activeUnit: WorkUnit?
    @Published var lastResult = ""
    @Published var pace = Pace()           // of the active unit
    @Published var batteryState: UIDevice.BatteryState = .unknown
    @Published var batteryLevel: Float = -1
    @Published var thermal: ProcessInfo.ThermalState = .nominal

    // Settings (persisted)
    @Published var onlyWhileCharging: Bool { didSet { save() } }
    @Published var autoFold: Bool { didSet { save() } }
    @Published var dimAfter: Int { didSet { save() } }        // minutes, 0 for never (Dimmer)
    @Published var dimMetrics: Bool { didSet { save() } }
    /// Folding utilization in percent: the share of the time that the CPU core may run (it is suspended for the rest of every
    /// 200 ms) and that the GPU may work (GPUFolding.limit)
    @Published var powerSetting: Int { didSet { save(); powerSettingChanged() } }
    @Published var gpuPowerSetting: Int { didSet { save(); gpu.settingsChanged() } }
    /// What of the device folds
    @Published var useCPU: Bool { didSet { save(); if !useCPU && cpuFolding { stop(reason: "the CPU was turned off in Settings") } } }
    @Published var useGPU: Bool { didSet { save(); gpu.hold(.off, !useGPU) } }
    var foldsOnGPU: Bool { useGPU && GPUFolding.supported }
    @Published var foldInBackground: Bool { didSet { save(); Background.shared.reset() } }
    @Published var account: Account { didSet { account.save() } }
    @Published var autoGetWork: Bool { didSet { save() } }
    @Published var autoUpload: Bool { didSet { save() } }
    @Published var smallUnits: Bool { didSet { save() } }
    @Published var thermalManage: Bool { didSet { save(); thermalManageChanged() } }
    /// The thermal state at which folding pauses: 2 = serious (default), 3 = critical
    @Published var hotLevel: Int { didSet { save(); hotLevelChanged() } }
    @Published var runThreads = 0          // threads of the current core run
    @Published private(set) var cooling = false   // everything is paused in place until the device is back at fair
    @Published private var cap = 100       // of the CPU's utilization: 5% lower each time the device gets hot
    @Published var load = Load()
    @Published var netBusy = false { didSet { applyIdleTimer() } }
    @Published var netStatus = ""          // what is being done, or what went wrong with it
    @Published private(set) var requesting: FahNet.Slot?   // what netStatus is about, if it is a request

    private var timer: Timer?
    private var meter = LoadMeter()
    private var coreLog = CoreLog(CoreLog.cpu)
    private var sharing = false             // the current core run was started to share the device with a GPU unit
    private var noted: (time: Double, step: Int64, commands: Double)?   // for the log, every minute
    private var used = ProcessorTime()
    private var restart = false             // the core stops only to start again with another number of threads
    @Published private(set) var restartText: String?   // why, until a while after
    private var restarted = Date()
    private var lastTick = Date()
    private var stopRetry: Timer?
    private var stopReason = ""
    private var bgTask: BGProcessingTask?
    private var bgAppTask: UIBackgroundTaskIdentifier = .invalid
    private var wasCharging = false
    private(set) var thermalSince = Date()

    /// Of the folding utilization, in percent
    static let minPower = 30, powerStep = 5
    static let powerChoices = Array(stride(from: 100, through: minPower, by: -powerStep))
    /// The CPU core gets a thread for every physical core. Next to a GPU unit it leaves two free for the threads that feed
    /// the GPU, which stands still while they wait for a processor.
    var threads: Int { gpu.active ? max(1, Engine.physicalCores - 2) : Engine.physicalCores }
    /// The number of processor cores that a request for a smaller unit names. Folding@home chooses CPU units by it: projects
    /// with large units ask for 6 or more (https://forum.foldingathome.org/viewtopic.php?p=373773), and there is hardly any
    /// work for fewer than 4.
    static let fewCores = 4
    private var gpu: GPUFolding { .shared }

    static func sysctlInt(_ name: String) -> Int? {
        var n: Int32 = 0; var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &n, &size, nil, 0) == 0 && n > 0 ? Int(n) : nil
    }
    /// Physical CPU cores (the core's threads beyond this only compete with each other)
    static let physicalCores: Int = {
        var n: Int32 = 0; var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &n, &size, nil, 0) == 0, n > 0 { return Int(n) }
        return ProcessInfo.processInfo.activeProcessorCount
    }()

    var isCharging: Bool { batteryState == .charging || batteryState == .full }

    private init() {
        let d = UserDefaults.standard
        onlyWhileCharging = d.object(forKey: "onlyWhileCharging") as? Bool ?? true
        autoFold = d.object(forKey: "autoFold") as? Bool ?? false
        dimAfter = d.object(forKey: "dimAfter") as? Int ?? 5
        dimMetrics = d.object(forKey: "dimMetrics") as? Bool ?? true
        func power(_ key: String) -> Int { (d.object(forKey: key) as? Int).map { max(Engine.minPower, $0) } ?? 100 }
        powerSetting = power("powerSetting")
        gpuPowerSetting = power("gpuPowerSetting")
        thermalManage = d.object(forKey: "thermalManage") as? Bool ?? true
        hotLevel = (d.object(forKey: "hotLevel") as? Int).map { $0 >= 3 ? 3 : 2 } ?? 2
        useCPU = d.object(forKey: "useCPU") as? Bool ?? true
        useGPU = d.object(forKey: "useGPU") as? Bool ?? true
        foldInBackground = d.object(forKey: "foldInBackground") as? Bool ?? false
        account = Account.load()
        autoGetWork = d.object(forKey: "autoGetWork") as? Bool ?? false
        autoUpload = d.object(forKey: "autoUpload") as? Bool ?? false
        smallUnits = d.object(forKey: "smallerUnits") as? Bool ?? true
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(onlyWhileCharging, forKey: "onlyWhileCharging")
        d.set(autoFold, forKey: "autoFold")
        d.set(dimAfter, forKey: "dimAfter")
        d.set(dimMetrics, forKey: "dimMetrics")
        d.set(powerSetting, forKey: "powerSetting")
        d.set(gpuPowerSetting, forKey: "gpuPowerSetting")
        d.set(useCPU, forKey: "useCPU")
        d.set(useGPU, forKey: "useGPU")
        d.set(foldInBackground, forKey: "foldInBackground")
        d.set(autoGetWork, forKey: "autoGetWork")
        d.set(autoUpload, forKey: "autoUpload")
        d.set(smallUnits, forKey: "smallerUnits")
        d.set(thermalManage, forKey: "thermalManage")
        d.set(hotLevel, forKey: "hotLevel")
    }

    // MARK: - startup

    func bootstrap() {
        let fm = FileManager.default
        for d in [Paths.client, Paths.work] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let info = Bundle.main.infoDictionary ?? [:]
        let dev = UIDevice.current
        logI("app", "Folding@mobile \(info["CFBundleShortVersionString"] ?? "?") build \(info["CFBundleVersion"] ?? "?"), cores \(CoreInfo.text(CoreInfo.cpu)), GPU cores \(CoreInfo.text(CoreInfo.gpu))")
        logI("app", "device \(Hardware.model) (\(dev.model)), \(dev.systemName) \(dev.systemVersion), \(ProcessInfo.processInfo.processorCount) CPUs (\(ProcessInfo.processInfo.activeProcessorCount) active), \(ProcessInfo.processInfo.physicalMemory / 1_048_576) MiB RAM")
        logI("app", "\(Hardware.cpu): \(Hardware.cores); \(Hardware.gpu), " + (GPUFolding.supported ? "in the background: \(Background.shared.gpuText)" : "not used: \(GPUFolding.unsupportedText)"))
        logI("app", "documents: \(Paths.documents.path)")
        logI("app", "account: \(account.isSet ? "\(account.user), team \(account.team)" : "not set"); get work automatically: \(autoGetWork), upload automatically: \(autoUpload)")

        dev.isBatteryMonitoringEnabled = true
        updatePower()
        wasCharging = isCharging
        NotificationCenter.default.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.powerChanged() }
        NotificationCenter.default.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.updatePower() }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.thermalChanged() }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
            logI("power", "low power mode \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
        }
        thermal = ProcessInfo.processInfo.thermalState
        gpu.watchBackground()
        Background.shared.checkLastTime()
        reload()
        Task { await submitAutomatically() }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
    }

    func reload() {
        units = WorkUnit.scan().filter { u in
            guard u.expired, u.id != activeUnit?.id, u.id != gpu.unit?.id else { return true }
            logW("units", "\(u.prcg) was not completed by its deadline: removing it")
            retire(u, "expired")
            return false
        }
        logI("units", "found \(units.count) work unit folder(s)")
        for u in units {
            logI("units", "\(u.id): \(u.slot == .gpu ? "GPU, " : "")\(u.prcg) data=\(u.hasData) checkpoint=\(u.hasCheckpoint) finished=\(u.finished) \(u.stepsDone)/\(u.stepsTotal) steps")
        }
    }

    /// Into the history, and off the device
    private func retire(_ u: WorkUnit, _ result: String) {
        History.add(u, result: result)
        try? FileManager.default.removeItem(at: u.dir)
    }

    // MARK: - power and thermal

    var powerText: String {
        // iOS 17+ gives apps the battery level in 5% steps only
        let level = batteryLevel >= 0 ? " · about \(Int((batteryLevel * 100).rounded()))%" : ""
        switch batteryState {
        case .charging: return "Charging" + level
        case .full: return "Full" + level
        case .unplugged: return "Not charging" + level
        default: return "Unknown"
        }
    }

    private func updatePower() {
        let st = UIDevice.current.batteryState, lvl = UIDevice.current.batteryLevel
        if st != batteryState { batteryState = st }
        if lvl != batteryLevel { batteryLevel = lvl }
    }

    private func powerChanged() {
        updatePower()
        let names: [UIDevice.BatteryState: String] = [.unknown: "unknown", .unplugged: "unplugged", .charging: "charging", .full: "full"]
        logI("power", "battery \(names[batteryState] ?? "?"), level \(Int(batteryLevel * 100))%")
        if !isCharging && onlyWhileCharging && coreState == .running {
            stop(reason: "device unplugged")
        }
        gpu.hold(.power, !isCharging && onlyWhileCharging)
        if isCharging && !wasCharging && autoFold && UIApplication.shared.applicationState == .active {
            logI("power", "charging started and auto-fold is on")
            autoStart()
        }
        wasCharging = isCharging
    }

    static let thermalNames = ["nominal", "fair", "serious", "critical"]

    /// The CPU limit the core runs with now
    var effectiveCpuLimit: Int { min(powerSetting, cap, Background.shared.cpuLimit ?? 100) }

    var cpuFolding: Bool { coreState == .running || coreState == .starting }
    /// Why the running unit stands still
    var pauseText: String? { Background.shared.paused ? "Paused" : cooling ? "Paused while the device cools down" : nil }

    /// Units that would miss their deadline if the CPU and the GPU both fold on like this
    @Published private(set) var late: Set<FahNet.Slot> = []
    private var lateChanges: Date?
    static var lateAfter = 120.0   // seconds

    /// Folding both makes each of them slower. The speeds go up and down, so this has to stay for two minutes to count.
    private func checkDeadlines() {
        guard cpuFolding, gpu.active, !gpu.holds.contains(.user), !gpu.holds.contains(.off) else { late = []; lateChanges = nil; return }
        guard coreState == .running, gpu.state == .folding, pauseText == nil, !gpu.paused else { return }
        var now: Set<FahNet.Slot> = []
        if activeUnit?.isLate(pace) == true { now.insert(.cpu) }
        if gpu.unit?.isLate(gpu.pace) == true { now.insert(.gpu) }
        guard now != late else { lateChanges = nil; return }
        let since = lateChanges ?? Date()
        lateChanges = since
        guard -since.timeIntervalSinceNow >= Self.lateAfter else { return }
        (late, lateChanges) = (now, nil)
        logW("fold", now.isEmpty ? "both units will be done by their deadlines" : "this device is too slow for both units: past its deadline would be " + now.map(\.rawValue).sorted().joined(separator: ", "))
    }

    /// What folds now, and how fast
    var speeds: [(name: String, text: String)] {
        var s: [(name: String, text: String)] = []
        if cpuFolding, let u = activeUnit { s.append(("CPU", pauseText == nil ? pace.speedText(steps: u.mdTotalSteps) : "Paused")) }
        if let t = gpu.speedText { s.append(("GPU", t)) }
        return s
    }
    var folding: [(unit: WorkUnit, pace: Pace, paused: Bool)] {
        var f: [(unit: WorkUnit, pace: Pace, paused: Bool)] = []
        if cpuFolding, let u = activeUnit { f.append((u, pace, pauseText != nil)) }
        if gpu.active, let u = gpu.unit { f.append((u, gpu.pace, gpu.paused)) }
        return f
    }
    /// Of all that folds now, estimated. nil while nothing does.
    var pointsPerDay: String? {
        let all = folding, on = all.filter { !$0.paused }.map { ($0.unit, $0.pace) }.filter { $0.0.terms != nil }
        guard !all.isEmpty else { return nil }
        if all.allSatisfy({ $0.unit.terms == nil }) { return "None (not assigned to this app)" }
        if on.isEmpty { return "Paused" }
        let points = on.compactMap { u, pace in u.pointsPerDay(pace) }
        return points.count == on.count ? Int(points.reduce(0, +)).formatted() : "Measuring"
    }

    func applyPause() { if cpuFolding { CoreBridge.shared.pause(cooling || Background.shared.paused) } }

    func applyCpuLimit() {
        if cpuFolding && !cooling { CoreBridge.shared.setCpuLimit(effectiveCpuLimit) }
    }

    private func powerSettingChanged() {
        cap = 100
        logI("thermal", "CPU folding utilization set to \(powerSetting)%")
        applyCpuLimit()
    }

    private func thermalManageChanged() {
        logI("thermal", thermalManage ? "slow down when hot: on" : "slow down when hot: off, iOS alone handles the heat")
        startOver()
    }
    private func hotLevelChanged() {
        logI("thermal", "slow down at \(Self.thermalNames[hotLevel])")
        startOver()
    }
    private func startOver() {
        cap = 100
        gpu.settingsChanged()
        checkHeat()
        applyCpuLimit()
    }

    /// iOS reports one thermal state for the whole device (nominal/fair/serious/critical).
    private func thermalChanged() {
        let new = ProcessInfo.processInfo.thermalState
        guard new != thermal else { return }
        thermal = new
        thermalSince = Date()
        logI("thermal", "thermal state \(Self.thermalNames[new.rawValue])")
        checkHeat()
    }

    /// With "Slow down when hot" everything pauses in place (no checkpoint, no restart) when the device gets as hot as set.
    /// Once it has been back at fair for 20 seconds, what was folding then goes on 5% lower: the CPU, the GPU or both.
    /// That lasts until a setting is changed or the app is started again.
    private func checkHeat() {
        if cooling {
            let cool = thermal.rawValue <= ProcessInfo.ThermalState.fair.rawValue && Date().timeIntervalSince(thermalSince) >= 20
            guard cool || !thermalManage else { return }
            cooling = false
        } else {
            guard thermalManage, thermal.rawValue >= hotLevel else { return }
            if coreState == .running && pauseText == nil { cap = max(Engine.minPower, effectiveCpuLimit - Engine.powerStep) }
            if gpu.state == .folding && !gpu.paused { gpu.slowDown() }
            cooling = true
        }
        logI("thermal", "\(Self.thermalNames[thermal.rawValue]): \(cooling ? "paused until the device is back at fair, then" : "going on with") CPU \(effectiveCpuLimit)%, GPU \(gpu.limit)%")
        applyCpuLimit()
        applyPause()
        gpu.hold(.heat, cooling)
    }

    /// What the heat does to what folds, for the Fold page
    var heatNote: String? {
        func limits(_ all: Bool) -> String {
            [(cpuFolding && (all || cap < powerSetting), "CPU at \(effectiveCpuLimit)%"), (gpu.active && (all || gpu.limit < gpuPowerSetting), "GPU at \(gpu.limit)%")]
                .filter(\.0).map(\.1).joined(separator: " and ")
        }
        let now = limits(cooling)
        return now.isEmpty ? nil : cooling ? "Paused until the device is back at Fair, then \(now)" : "Slower since the device got hot: \(now)"
    }

    func canFold(userInitiated: Bool) -> String? {
        if onlyWhileCharging && !isCharging && !userInitiated { return "Not charging" }
        return nil
    }

    // MARK: - running

    /// The one that is due first; those that are not due at all come last, the one that is furthest first.
    func nextUnit(_ slot: FahNet.Slot = .cpu) -> WorkUnit? {
        func order(_ u: WorkUnit) -> (Date, Double, String) { (u.deadline ?? .distantFuture, -u.progress, u.id) }
        return units.filter { $0.slot == slot && $0.hasData && !$0.finished && !$0.expired && $0.coreProblem == nil }
            .min { order($0) < order($1) }
    }
    /// The unit as far as it is now. `units` is as old as the last reload.
    func current(_ u: WorkUnit) -> WorkUnit {
        for (live, pace) in [(activeUnit, pace), (gpu.active ? gpu.unit : nil, gpu.pace)] {
            if let live, live.id == u.id { return live.at(pace) }
        }
        return u
    }

    /// Starts what can start without the user: a GPU unit only if StikDebug has started the app.
    private func autoStart() {
        guard canFold(userInitiated: false) == nil else { return }
        if Windows.shared.ready { startGPU() }
        if useCPU && coreState == .idle { startFolding(userInitiated: false) }
    }

    /// Folds a GPU unit, after requesting one if there is none and that is automatic. One in each launch of the app: a unit
    /// that is requested after that would only wait.
    func startGPU() {
        guard foldsOnGPU, gpu.state == .idle else { return }
        if let u = nextUnit(.gpu) { gpu.start(u) }
        else if requestsWork(.gpu) && !Windows.shared.used { Task { await getWork(.gpu, thenFold: true) } }
    }

    /// Makes room for a GPU unit
    func gpuStarted() {
        applyIdleTimer()
        fitCore()
    }
    /// Gives a running core the number of threads that fits, when a GPU unit has started or ended next to it. The core starts
    /// again from its checkpoint for that.
    private func fitCore() {
        guard coreState == .running && sharing != gpu.active else { return }
        restart = true
        restarted = Date()
        restartText = "Started again with \(threads) threads" + (gpu.active ? ", to share the device with the GPU unit" : ", since the GPU unit has ended")
        stop(reason: "starting again with \(threads) threads, " + (gpu.active ? "to share the device with a GPU unit" : "since the GPU unit has ended"))
    }

    /// Logs once a minute how fast it folds and how busy the device is
    private func note() {
        guard cpuFolding || gpu.active else { noted = nil; used = ProcessorTime(); return }
        let now = (time: ProcessInfo.processInfo.systemUptime, step: CoreBridge.shared.step, commands: GPUFolding.commands)
        guard let a = noted else { noted = now; _ = used.since(); return }
        let t = now.time - a.time
        guard t >= 60 else { return }
        noted = now
        let cpuSpeed: Double = a.step > 0 && now.step > a.step ? Double(now.step - a.step) / t : 0
        let gpuFolds = gpu.active && !gpu.paused, gpuSpeed: Double = gpuFolds ? gpu.pace.perSecond * Double(gpu.unit?.mdTotalSteps ?? 0) : 0
        logI("load", String(format: "%@, GPU %@, %d of %d cores available, %@; CPU unit %.1f steps/s at %d%%, GPU unit %.1f steps/s, %.0f commands/s at %d%%; the app's time: %@",
                            load.kinds.map { "\($0.kind.name.lowercased()) cores \(Load.text($0.share))" }.joined(separator: ", "), Load.text(load.gpu), ProcessInfo.processInfo.activeProcessorCount, Engine.physicalCores,
                            Self.thermalNames[thermal.rawValue], cpuSpeed, cpuFolding ? effectiveCpuLimit : Int(0), gpuSpeed, (now.commands - a.commands) / t,
                            gpuFolds ? gpu.limit : Int(0), used.since()))
    }

    func gpuEnded(_ u: WorkUnit?, _ code: Int32) {
        reload()
        applyIdleTimer()
        fitCore()
        applyCpuLimit()
        if let u { settle(u, code) }
        if autoFold { autoStart() }
        if code == 100 { Task { await submitAutomatically() } }
    }

    /// Exit codes after which a unit can't be completed
    static let hopeless: Set<Int32> = [111, 112, 113, 114, 116, 118, 123]
    /// What a core's exit code means for a unit from the servers. Results that it has written before it failed say why, and
    /// must not pass for good ones. A unit that can't be completed goes back at once.
    private func settle(_ u: WorkUnit, _ code: Int32) {
        guard u.isNetwork, ![98, 100, 102, 127].contains(code) else { return }   // done, or goes on from its checkpoint
        let results = WorkUnit.load(u.dir).finished
        if results { FahNet.updateState(u.dir, ["failed": CoreBridge.describe(code)]); reload() }
        guard Engine.hopeless.contains(code) else { return }
        logW("fold", "\(u.prcg) cannot be completed (\(CoreBridge.describe(code))); returning it to the server")
        Task {
            await netFree()
            if results { await upload(WorkUnit.load(u.dir)) } else { await dump(u, failed: CoreBridge.describe(code)) }
        }
    }

    func startFolding(userInitiated: Bool) {
        guard useCPU, coreState == .idle else { return }
        reload()
        if let why = canFold(userInitiated: userInitiated) { logW("fold", "not starting: \(why)"); lastResult = why; return }
        guard let u = nextUnit() else {
            let blocked = units.filter { $0.slot == .cpu && $0.hasData && !$0.finished && !$0.expired && $0.coreProblem != nil }
            if requestsWork(.cpu) && !blocked.contains(where: \.isNetwork) {
                Task { await self.getWork(thenFold: true) }
                return
            }
            lastResult = blocked.isEmpty ? noUnit(.cpu)
                : "\(blocked[0].prcg) can't run: \(blocked[0].coreProblem ?? ""). Return it in Work Units."
            logW("fold", "no runnable work unit in \(Paths.work.path)")
            return
        }
        run(unit: u, threads: threads)
    }

    // MARK: - network

    /// Why no unit can be requested now, if so: this device takes one unit for the CPU and one for the GPU at a time.
    func whyNoRequest(_ slot: FahNet.Slot) -> String? {
        if slot == .gpu && !GPUFolding.supported { return GPUFolding.unsupportedText }
        if !account.isSet { return "Set your user name in Settings > Account first." }
        return units.first { $0.slot == slot && $0.isNetwork && !$0.finished && !$0.expired }
            .map { _ in "This device already has a \(slot.rawValue.uppercased()) unit to complete." }
    }

    /// Whether a new unit is requested automatically. Not while the results of one wait for the check on a PC.
    func requestsWork(_ slot: FahNet.Slot) -> Bool { autoGetWork && waiting(slot) == nil }
    private func waiting(_ slot: FahNet.Slot) -> WorkUnit? { units.first { $0.slot == slot && $0.needsCheck } }
    /// What to do when there is no unit to fold
    func noUnit(_ slot: FahNet.Slot) -> String {
        if autoGetWork, let u = waiting(slot) { return "Check \(u.prcg) on a PC first, or request another unit in Work Units." }
        return "No \(slot.rawValue.uppercased()) unit to fold. Request one in Work Units."
    }

    /// The user confirms that a PC got the same results as this device.
    func confirm(_ u: WorkUnit) {
        Verification.confirm(u)
        reload()
        Task { await submitAutomatically() }
    }

    /// One thing at a time
    @MainActor
    private func netFree() async { while netBusy { try? await Task.sleep(for: .seconds(1)) } }

    /// A request that is made again, as the server was busy or wasn't reached
    struct Retry {
        let id = UUID(), number: Int, count: Int, thenFold: Bool, why: String, at: Date
        var text: String { "\(why). Next try at \(at.formatted(date: .omitted, time: .standard))." }
    }
    @Published private(set) var retries: [FahNet.Slot: Retry] = [:] { didSet { applyIdleTimer() } }
    /// Whether folding goes on as soon as the servers have answered
    var gettingWork: Bool { netBusy || retries.values.contains { $0.thenFold } }

    /// After 2 s, then twice as long each time, up to 512 s, as the desktop client does
    @MainActor
    private func tryLater(_ slot: FahNet.Slot, _ r: Retry) {
        retries[slot] = r
        logI("net", "retry #\(r.count) of the \(slot.rawValue.uppercased()) request at \(r.at.formatted(date: .omitted, time: .standard))")
        DispatchQueue.main.asyncAfter(deadline: .now() + r.at.timeIntervalSinceNow) {
            guard self.retries[slot]?.id == r.id else { return }
            if slot == .cpu ? !self.useCPU : !self.foldsOnGPU { return self.cancelRequest(slot) }
            if r.thenFold && self.canFold(userInitiated: false) != nil { return self.cancelRequest(slot) }
            Task { await self.getWork(slot, thenFold: r.thenFold, again: r) }
        }
    }
    func cancelRequest(_ slot: FahNet.Slot) { retries[slot] = nil }

    /// Requests and downloads a new work unit from the Folding@home servers.
    @MainActor
    func getWork(_ slot: FahNet.Slot = .cpu, thenFold: Bool, again: Retry? = nil) async {
        if thenFold || again != nil { await netFree() }
        guard !netBusy, again == nil || retries[slot]?.id == again?.id else { return }
        retries[slot] = nil
        if let why = whyNoRequest(slot) { if slot == .cpu { lastResult = why }; logW("net", "no \(slot.rawValue.uppercased()) unit requested: \(why)"); return }
        netBusy = true; requesting = slot; netStatus = "Requesting a \(slot.rawValue.uppercased()) work unit…"
        defer { netBusy = false }
        let cpus = smallUnits ? min(threads, Engine.fewCores) : threads, number = again?.number ?? FahNet.nextWUNumber(slot)
        do {
            let id = try await Task.detached { try await FahNet.getWork(account: self.account, slot: slot, cpus: cpus, number: number) }.value
            logI("net", "downloaded work unit \(id)")
            netStatus = ""
            reload()
            guard thenFold, canFold(userInitiated: false) == nil else { return }
            if slot == .gpu { startGPU() } else if coreState == .idle { startFolding(userInitiated: false) }
        } catch {
            netStatus = "Assignment failed: \(error.localizedDescription)"
            logE("net", netStatus)
            guard FahNet.isTemporary(error) else { return }
            netStatus = ""
            let count = (again?.count ?? 0) + 1
            tryLater(slot, Retry(number: number, count: count, thenFold: thenFold, why: error.localizedDescription, at: Date() + pow(2, Double(min(9, count)))))
        }
    }

    /// Uploads one finished unit that Folding@home assigned to this app.
    @MainActor
    func upload(_ u: WorkUnit) async {
        guard u.canUpload, !netBusy else { return }
        netBusy = true; requesting = nil; netStatus = "Submitting \(u.prcg)…"
        defer { netBusy = false }
        do {
            let res = try await Task.detached { try await FahNet.upload(dir: u.dir) }.value
            logI("net", "\(u.prcg) uploaded: \(res)")   // whatever it is, the server is done with the unit
            netStatus = ""
            retire(u, u.failed.map { "failed: \($0)" } ?? res)
            reload()
        } catch {
            netStatus = "Submitting failed: \(error.localizedDescription)"
            logE("net", netStatus)
            guard error is FahNet.NetError, let d = u.deadline, d < Date() else { return }
            retire(u, "expired")   // too late, and the server has turned it down
            reload()
        }
    }

    @MainActor
    func uploadPending() async {
        for u in units where u.canUpload { await netFree(); await upload(u) }
    }

    @MainActor
    func dump(_ u: WorkUnit, failed: String? = nil) async {
        do {
            try await FahNet.dump(dir: u.dir)
            retire(u, failed.map { "failed: \($0)" } ?? "dumped")
        } catch { logE("net", "dump failed: \(error.localizedDescription)") }
        reload()
    }

    private func run(unit: WorkUnit, threads: Int) {
        let core: CoreInfo
        switch unit.core {
        case .success(let c): core = c
        case .failure(let e):
            lastResult = "\(unit.prcg) can't run: \(e.text)"
            logW("fold", lastResult)
            return
        }
        unit.rotateLog()
        activeUnit = unit
        lastResult = ""
        runThreads = threads
        coreState = .starting
        coreLog = CoreLog(CoreLog.cpu)
        pace = Pace(from: unit.progress)
        applyIdleTimer()
        let limit = effectiveCpuLimit
        sharing = gpu.active
        logI("fold", "running \(unit.id) (\(unit.prcg)) on core \(core.name) \(core.version) with \(threads) threads, CPU limit \(limit)%, root \(Paths.work.path)")
        CoreBridge.shared.start(core: core, workRoot: Paths.work, unitID: unit.id, threads: threads, cpuLimit: limit, besideGPU: sharing) { [weak self] rc in
            self?.coreExited(rc)
        }
    }

    static let byUser = "stopped by user"
    func stop(reason: String) {
        guard coreState == .running || coreState == .starting else { return }
        coreState = .stopping
        stopReason = reason
        logI("fold", "stopping: \(reason)")
        CoreBridge.shared.interrupt(reason: reason)
        stopRetry?.invalidate()
        stopRetry = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            CoreBridge.shared.interrupt(reason: reason + " (retry)")
        }
    }

    private func coreExited(_ rc: Int32) {
        stopRetry?.invalidate(); stopRetry = nil
        if rc == 102 { activeUnit?.saveStep() }
        tick()
        switch rc {
        case 100: lastResult = "\(activeUnit?.prcg ?? "The unit") is finished"
        case 102: lastResult = restart || stopReason == Engine.byUser ? "" : "Stopped: \(stopReason)"
        default: lastResult = "The core ended: \(CoreBridge.describe(rc)) (\(rc))"
        }
        if var u = activeUnit {
            u.refresh()
            if rc == 100 {
                if u.isNetwork {
                    logI("fold", "\(u.prcg) finished\(u.needsCheck ? ", to be checked on a PC" : autoUpload ? ", uploading" : "; submit it in Work Units (that isn't automatic)")")
                } else {
                    logI("fold", "\(u.id) finished. It was not assigned to this app, so its results stay local in wuresults_01.dat.")
                }
            } else { settle(u, rc) }
        }
        let again = restart && rc == 102
        restart = false
        coreState = .idle
        activeUnit = nil
        applyIdleTimer()
        reload()
        if bgAppTask != .invalid {
            logI("bg", "core checkpointed, ending background time")
            UIApplication.shared.endBackgroundTask(bgAppTask); bgAppTask = .invalid
        }
        if let t = bgTask {
            logI("bg", "background processing task finished")
            t.setTaskCompleted(success: rc == 100 || rc == 102)
            bgTask = nil
            scheduleBackgroundTask()
        }
        if again { startFolding(userInitiated: true) }
        if rc == 100 { Task { await goOn() } }
    }

    /// After the CPU has finished a unit: returns all results that are still here and starts the next unit, as far as
    /// each of them is automatic.
    @MainActor
    private func goOn() async {
        await submitAutomatically()
        if autoGetWork && useCPU && coreState == .idle { startFolding(userInitiated: false) }
    }
    /// Also when the app comes to the screen, for what couldn't be submitted before
    @MainActor
    private func submitAutomatically() async { if autoUpload { await uploadPending() } }

    /// The screen stays on while the app folds, or is about to: locking it would stop that.
    func applyIdleTimer() {
        let on = coreState != .idle || gettingWork || gpu.active && !gpu.holds.contains(.user) && !gpu.holds.contains(.power)
        if UIApplication.shared.isIdleTimerDisabled != on {
            UIApplication.shared.isIdleTimerDisabled = on
            logD("app", "idle timer \(on ? "disabled (screen stays on)" : "enabled")")
        }
    }

    // MARK: - progress

    private func tick() {
        let now = Date()
        let dt = min(max(0, now.timeIntervalSince(lastTick)), 5)
        lastTick = now
        if CoreBridge.shared.isRunning && coreState == .starting {
            coreState = .running
            applyPause()   // the shim clears the pause when a run starts
            fitCore()      // for a GPU unit that has started meanwhile
        }
        checkHeat()
        updatePower()   // the level notification comes at most once a minute
        gpu.tick(dt)
        let l = meter.sample()
        if l != load { load = l }
        updateUnit(dt)
        if restartText != nil, !cpuFolding && coreState != .stopping || now.timeIntervalSince(restarted) > 30 { restartText = nil }
        checkDeadlines()
        note()
        Background.shared.tick()
        Dimmer.shared.tick()
    }

    private func updateUnit(_ dt: Double) {
        guard var u = activeUnit else { return }
        u = WorkUnit.load(u.dir)
        u.setStep(CoreBridge.shared.step, live: true)
        pace.update(u.progress, ran: coreState == .running && pauseText == nil ? dt : 0, finished: u.finished)
        activeUnit = u
        coreLog.copy(u.dir.appendingPathComponent("logfile_01.txt"))
    }

    // MARK: - app lifecycle / background

    func didEnterBackground() {
        Background.shared.leave { stays in
            if stays { self.applyCpuLimit() } else { self.stopInBackground() }
        }
    }

    /// Without the window (Background) iOS suspends the app.
    func stopInBackground() {
        guard coreState == .running || coreState == .starting, bgTask == nil else {
            scheduleBackgroundTask()
            return
        }
        bgAppTask = UIApplication.shared.beginBackgroundTask(withName: "checkpoint") { [weak self] in
            logW("bg", "background time expired before the core stopped")
            if let s = self, s.bgAppTask != .invalid { UIApplication.shared.endBackgroundTask(s.bgAppTask); s.bgAppTask = .invalid }
        }
        stop(reason: "app moved to the background")
        scheduleBackgroundTask()
    }

    func willEnterForeground() {
        Background.shared.comeBack()
        updatePower()
        thermalChanged()
        reload()
        if autoFold { autoStart() }
        Task { await submitAutomatically() }
    }

    func scheduleBackgroundTask() {
        let r = BGProcessingTaskRequest(identifier: Engine.bgTaskID)
        r.requiresExternalPower = true
        r.requiresNetworkConnectivity = false
        r.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(r)
            logI("bg", "background processing task scheduled (needs external power)")
        } catch {
            logW("bg", "cannot schedule background task: \(error.localizedDescription)")
        }
    }

    func handleBackgroundTask(_ task: BGProcessingTask) {
        logI("bg", "background processing task started (charging: \(isCharging))")
        if Background.shared.window == .open { return task.setTaskCompleted(success: true) }   // already folds
        bgTask = task
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async { self?.stop(reason: "background task expired") }
        }
        DispatchQueue.main.async {
            if self.coreState == .idle && !self.gpu.active { self.startFolding(userInitiated: false) }
            if self.coreState == .idle {
                logI("bg", "nothing to fold in background")
                task.setTaskCompleted(success: true); self.bgTask = nil
            }
        }
    }
}
