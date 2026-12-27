import Foundation

/// Progress and speed of the running unit. The step is known all the time, except for GPU units with an integrator that
/// MetalCL doesn't know: then only every percent, and in between it is estimated from the speed. The speed is that of the
/// last minute if there were enough reports in it, else of the last 15.
struct Pace {
    private(set) var progress: Double       // 0...1, never past the next whole percent before the core reports it
    private(set) var perSecond: Double = 0  // of the time that the core ran, pauses don't count
    private var ran: Double = 0
    private var reports: [(ran: Double, progress: Double)] = []   // of the last 15 minutes
    private var last: (ran: Double, progress: Double)?

    init(from progress: Double = 0) { self.progress = progress }

    /// `ran` seconds more have passed for the core, which now reports `p`.
    mutating func update(_ p: Double, ran seconds: Double, finished: Bool = false) {
        ran += seconds
        if p != last?.progress {
            last = (ran, p)
            if p > 0 {
                reports.append((ran, p))
                reports.removeAll { ran - $0.ran > 900 }
                let lately = reports.first { ran - $0.ran <= 60 && ran - $0.ran > 10 }
                if let a = lately ?? reports.first, let b = reports.last, b.ran - a.ran > 10, b.progress > a.progress {
                    perSecond = (b.progress - a.progress) / (b.ran - a.ran)
                }
            }
        }
        var now = p
        if perSecond > 0, let l = last, !finished {
            now = min(p + perSecond * (ran - l.ran), (floor(p * 100 + 1e-6) + 1) / 100 - 0.00005, 1)
        }
        progress = max(progress, now, p)
    }
    /// For a unit of so many steps
    func speedText(steps: Int64?) -> String {
        let hour = perSecond * Double(steps ?? 0) * 3600
        return hour > 0 ? "\(Int(hour.rounded()).formatted()) steps/hour" : "Measuring"
    }
    var left: Double? { perSecond > 0 ? (1 - progress) / perSecond : nil }   // seconds
}

/// Copies new lines of a log that something else writes into the app's: those of the cores into its file too, and the rest
/// only for the Logs page.
struct CoreLog {
    static let cpu = "core-log", gpu = "gpu-core-log", wine = "wine", openCL = "opencl", openMM = "openmm"   // categories
    static let most: UInt64 = 256 * 1024   // of the rest, at a time
    let category: String
    private var kept: Bool { category == CoreLog.cpu || category == CoreLog.gpu }
    private var offset: UInt64 = 0

    /// `after`: a log that goes on from an earlier run, which is left out
    init(_ category: String, after old: URL? = nil) {
        self.category = category
        if let old, let n = try? FileManager.default.attributesOfItem(atPath: old.path)[.size] as? UInt64 { offset = n }
    }

    mutating func copy(_ url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0 }
        guard size > offset else { return }
        if !kept && size - offset > CoreLog.most { offset = size - CoreLog.most }
        try? h.seek(toOffset: offset)
        guard let d = try? h.readToEnd(), let end = d.lastIndex(of: 10) else { return }
        let text = d[d.startIndex...end]
        offset += UInt64(text.count)
        let lines = String(decoding: text, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        if kept { for line in lines { Log.shared.log(.info, category, line) } } else { Log.shared.show(lines, category) }
    }
}
