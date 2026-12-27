import Foundation
import os

/// App-wide logger: writes to Documents/logs/app-<date>.log (visible in the Files app),
/// to the unified system log (Console.app, subsystem org.foldingathome.mobile) and keeps the
/// last lines in memory for the Logs tab.
final class Log: ObservableObject {
    enum Level: Int, Comparable {
        case debug = 0, info, warning, error
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        var tag: String { ["D", "I", "W", "E"][rawValue] }
    }

    struct Line: Identifiable {
        let id: Int
        let date: Date
        let level: Level
        let category: String
        let text: String
    }

    static let shared = Log()

    @Published private(set) var lines: [Line] = []
    @Published private(set) var others: [String: [Line]] = [:]   // by category: logs that have files of their own
    private var nextID = 0
    private let queue = DispatchQueue(label: "log")
    private let osLog = Logger(subsystem: "org.foldingathome.mobile", category: "app")
    private var handle: FileHandle?
    private(set) var fileURL: URL
    private let maxLines = 3000, maxOthers = 1500
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return f
    }()

    private init() {
        let dir = Paths.logs
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyyMMdd"
        fileURL = dir.appendingPathComponent("app-\(day.string(from: Date())).log")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    func log(_ level: Level, _ category: String, _ text: String) {
        let now = Date()
        queue.async {
            let s = "\(self.fmt.string(from: now)) \(level.tag) [\(category)] \(text)\n"
            if let d = s.data(using: .utf8) { try? self.handle?.write(contentsOf: d) }
        }
        switch level {
        case .debug: osLog.debug("[\(category, privacy: .public)] \(text, privacy: .public)")
        case .info: osLog.info("[\(category, privacy: .public)] \(text, privacy: .public)")
        case .warning: osLog.warning("[\(category, privacy: .public)] \(text, privacy: .public)")
        case .error: osLog.error("[\(category, privacy: .public)] \(text, privacy: .public)")
        }
        let publish = {
            self.lines.append(Line(id: self.nextID, date: now, level: level, category: category, text: text))
            self.nextID += 1
            if self.lines.count > self.maxLines { self.lines.removeFirst(self.lines.count - self.maxLines) }
        }
        if Thread.isMainThread { publish() } else { DispatchQueue.main.async(execute: publish) }
    }

    /// Lines that are in another file already. The time is when they were read there. On the main thread.
    func show(_ texts: [String], _ category: String) {
        let now = Date(), new = texts.suffix(maxOthers)
        var all = others[category] ?? []
        for t in new { all.append(Line(id: nextID, date: now, level: .debug, category: category, text: t)); nextID += 1 }
        others[category] = all.suffix(maxOthers)
    }

    func flush() { queue.sync { try? handle?.synchronize() } }

    /// All log files, newest first (for sharing)
    func allLogFiles() -> [URL] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Paths.logs, includingPropertiesForKeys: nil)) ?? []
        return files.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

func logD(_ c: String, _ t: String) { Log.shared.log(.debug, c, t) }
func logI(_ c: String, _ t: String) { Log.shared.log(.info, c, t) }
func logW(_ c: String, _ t: String) { Log.shared.log(.warning, c, t) }
func logE(_ c: String, _ t: String) { Log.shared.log(.error, c, t) }

enum Paths {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    /// Like the desktop client's data folder: work/ has a folder for each unit
    static let client = documents.appendingPathComponent("FAHClient", isDirectory: true)
    static let work = client.appendingPathComponent("work", isDirectory: true)
    static let logs = documents.appendingPathComponent("logs", isDirectory: true)
    static let frameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
}
