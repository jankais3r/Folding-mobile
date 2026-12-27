import Foundation
import Darwin
import Metal

/// A kind of processor cores, by the name that iOS gives it: Super, Performance or Efficiency. Since the M5 and the A20 Pro,
/// Apple calls the fastest ones super cores. "Performance" is what they were called before, and now also a kind in between.
struct CoreKind: Equatable {
    let name: String, count: Int
}

/// The device's processors
enum Hardware {
    static let gpu = MTLCreateSystemDefaultDevice()?.name ?? "GPU"   // "Apple A19 Pro GPU"
    static let cpu = gpu.hasSuffix(" GPU") ? gpu.dropLast(3) + "CPU" : "CPU"
    static let model: String = {   // "iPhone18,1"
        var s = utsname(); uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
    }()

    /// The kinds of cores that this device has, the fastest first
    static let kinds: [CoreKind] = {
        let k = (0..<8).compactMap { i in
            Engine.sysctlInt("hw.perflevel\(i).physicalcpu").map { CoreKind(name: name(i) ?? (i == 0 ? "Performance" : "Efficiency"), count: $0) }
        }
        return k.isEmpty ? [CoreKind(name: "CPU", count: Engine.physicalCores)] : k
    }()
    private static func name(_ level: Int) -> String? {
        var text = [CChar](repeating: 0, count: 64), size = text.count - 1
        guard sysctlbyname("hw.perflevel\(level).name", &text, &size, nil, 0) == 0, text[0] != 0 else { return nil }
        return String(cString: text)
    }
    /// "2 performance and 4 efficiency cores"
    static let cores: String = {
        guard kinds.count > 1 else { return "\(kinds[0].count) cores" }
        let each = kinds.map { "\($0.count) \($0.name.lowercased())" }
        return each.dropLast().joined(separator: ", ") + " and " + each.last! + " cores"
    }()
}

/// How busy the device is, as shares of the time: the average of its cores of each kind, whatever they work for, and the
/// GPU's work for MetalCL (iOS doesn't tell apps about the rest, which is little).
struct Load: Equatable {
    var cores: [Double?] = []   // as Hardware.kinds
    var gpu: Double = 0

    /// With their names, the slowest first
    var kinds: [(kind: CoreKind, share: Double?)] { Hardware.kinds.enumerated().reversed().map { ($1, $0 < cores.count ? cores[$0] : nil) } }

    static func text(_ share: Double?) -> String { share.map { "\(Int(($0 * 100).rounded()))%" } ?? "-" }
}

/// The app's own processor time between two calls, on the fastest cores and the others, for the log
struct ProcessorTime {
    private var last: CPUTime?

    mutating func since() -> String {
        var t = CPUTime()
        guard cpu_time(&t) == 0 else { return "unknown" }
        defer { last = t }
        guard let a = last else { return "unknown" }
        let all = t.time - a.time, fast = t.fast_time - a.fast_time
        return String(format: "%.0f s on the fastest cores, %.0f s on the others", fast, all - fast) + (all > 0.1 && t.cycles > 0 ? String(format: ", at %.1f GHz on average", (t.cycles - a.cycles) / all / 1e9) : "")
    }
}

/// Measures over the last few calls of sample()
struct LoadMeter {
    /// Clock ticks of one processor since the device started. They are 32 bits wide and wrap around.
    struct Ticks { var busy: UInt32, idle: UInt32 }
    struct Sample { let time: Double, cpus: [Ticks], gpu: Double }
    private var samples: [Sample] = []

    mutating func sample() -> Load { add(Sample(time: ProcessInfo.processInfo.systemUptime, cpus: Self.ticks(), gpu: Self.gpuSeconds())) }

    mutating func add(_ s: Sample) -> Load {
        if samples.last?.cpus.count != s.cpus.count { samples = [] }
        samples.append(s)
        if samples.count > 4 { samples.removeFirst() }
        guard let a = samples.first, s.time > a.time else { return Load() }
        let shares = zip(a.cpus, s.cpus).map { old, new -> Double in
            let busy = Double(new.busy &- old.busy), idle = Double(new.idle &- old.idle)
            return busy + idle > 0 ? busy / (busy + idle) : 0
        }
        let kinds = Hardware.kinds, slower = kinds.dropFirst().reduce(0) { $0 + $1.count }
        guard shares.count >= slower else { return Load() }
        var cores = [Double?](repeating: nil, count: kinds.count), next = 0
        for i in Self.slowestFirst ? kinds.indices.reversed() : Array(kinds.indices) {
            let n = i == 0 ? shares.count - slower : kinds[i].count
            if n > 0 { cores[i] = shares[next..<next + n].reduce(0, +) / Double(n) }
            next += n
        }
        return Load(cores: cores, gpu: min(1, max(0, (s.gpu - a.gpu) / (s.time - a.time))))
    }

    private static let host = mach_host_self()
    private static func ticks() -> [Ticks] {
        var n: natural_t = 0, info: processor_info_array_t?, count: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &n, &info, &count) == KERN_SUCCESS, let t = info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: t)), vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.size)) }
        return (0..<Int(n)).map { i in
            let c = t + i * Int(CPU_STATE_MAX)
            func at(_ state: Int32) -> UInt32 { UInt32(bitPattern: c[Int(state)]) }
            return Ticks(busy: at(CPU_STATE_USER) &+ at(CPU_STATE_SYSTEM) &+ at(CPU_STATE_NICE), idle: at(CPU_STATE_IDLE))
        }
    }

    /// The seconds that MetalCL's work has kept the GPU busy; 0 as long as nothing has loaded MetalCL
    private static var worked: (@convention(c) () -> Double)?
    private static func gpuSeconds() -> Double {
        if worked == nil, let h = dlopen(GPUFolding.metalCL, RTLD_NOW | RTLD_NOLOAD) {
            worked = dlsym(h, "mcl_worked").map { unsafeBitCast($0, to: (@convention(c) () -> Double).self) }
        }
        return worked?() ?? 0
    }

    /// Whether the processors are numbered from the slowest kind on, as on every iPhone so far. iOS runs background threads
    /// only on the slowest.
    private static let slowestFirst: Bool = {
        guard let slowest = Hardware.kinds.last, Hardware.kinds.count > 1 else { return true }
        var cpu = 0
        let done = DispatchSemaphore(value: 0)
        let t = Thread {
            pthread_cpu_number_np(&cpu)
            done.signal()
        }
        t.qualityOfService = .background
        t.start()
        guard done.wait(timeout: .now() + 0.5) == .success else { return true }
        logD("load", "a background thread runs on processor \(cpu)")
        return cpu < slowest.count
    }()
}
