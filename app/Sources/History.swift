import Foundation

/// The units this app is done with: submitted, failed, returned or expired. Kept after their folders are gone.
enum History {
    struct Entry: Codable, Identifiable {
        var id: String
        var prcg: String
        var result: String
        var date: Date
        // Not in every entry
        var slot: String?, core: String?, user: String?
        var assigned: Date?, completed: Date?
        var steps: Int64?, credit: Double?, points: Double?   // without and with the estimated bonus

        /// Project, run, clone and gen
        var numbers: [Int]? {
            let n = prcg.split(separator: " ").compactMap { Int($0.dropFirst()) }
            return n.count == 4 ? n : nil
        }
        var title: String { prcg + (slot.map { " · " + $0.uppercased() } ?? "") }
        var accepted: Bool { result == "credited" }
        var expired: Bool { result == "expired" }
        var resultText: String {
            switch result {
            case "credited": return "Submitted"
            case "dumped": return "Returned unfinished"
            default: return result.prefix(1).uppercased() + result.dropFirst()
            }
        }
    }

    static let key = "history"   // of the UserDefaults
    static func entries(_ stored: Data?) -> [Entry] { stored.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] }
    private static var all: [Entry] {
        get { entries(UserDefaults.standard.data(forKey: key)) }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
    static func remove(_ ids: [String]) { all.removeAll { ids.contains($0.id) } }

    static func add(_ u: WorkUnit, result: String) {
        let now = Date()
        var e = Entry(id: u.id, prcg: u.prcg, result: result, date: now)
        e.slot = u.slot.rawValue
        e.core = u.coreName
        e.user = Account.load().user
        e.assigned = u.terms?.requested
        e.completed = u.completed
        e.steps = u.mdTotalSteps
        e.credit = u.terms?.credit
        e.points = e.accepted ? u.terms?.points(at: now) : nil
        all = [e] + all.filter { $0.id != u.id }.prefix(199)
    }
}
