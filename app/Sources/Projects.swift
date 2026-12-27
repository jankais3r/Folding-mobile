import SwiftUI

/// Folding@home's public statistics (api.foldingathome.org, which its own web pages use too)
enum API {
    static func get(_ path: String) async throws -> Any {
        guard let url = URL(string: "https://api.foldingathome.org" + path) else { throw URLError(.badURL) }
        let r = try await HTTP.get(url, timeout: 30)
        guard r.code == 200 else { throw NSError(domain: "api", code: r.code, userInfo: [NSLocalizedDescriptionKey: "\(url.path): HTTP \(r.code)"]) }
        return try JSONSerialization.jsonObject(with: r.body)
    }
    static func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0) } }

    /// What the user got for a unit, once the statistics have it
    static func credit(_ numbers: [Int], user: String) async throws -> Int? {
        let path = zip(["project", "run", "clone", "gen"], numbers).map { "/\($0)/\($1)" }.joined()
        let entries = try await get(path) as? [[String: Any]] ?? []
        return entries.first { ($0["user"] as? String)?.lowercased() == user.lowercased() }.flatMap { int($0["credit"]) }
    }
}

/// What the researchers say about a project
struct Project: Codable {
    var cause = "", manager = "", institution = "", description = "", about = ""   // the last two in HTML
    var picture: Data?
    var fetched = Date()

    init?(_ d: [String: Any]) {
        func text(_ k: String) -> String { (d[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        cause = text("cause"); manager = text("manager"); institution = text("institution")
        description = text("description"); about = text("mdescription")
        picture = Data(base64Encoded: text("thumb"), options: .ignoreUnknownCharacters).flatMap { $0.isEmpty ? nil : $0 }
        if description.isEmpty && manager.isEmpty { return nil }
    }

    static func causeName(_ cause: String) -> String {
        switch cause {
        case "", "unspecified": return "Not specified"
        case "alzheimers": return "Alzheimer's disease"
        case "huntingtons": return "Huntington's disease"
        case "parkinsons": return "Parkinson's disease"
        case "covid-19": return "COVID-19"
        default: return cause.prefix(1).uppercased() + cause.dropFirst()
        }
    }
}

/// Keeps the descriptions on the device, for units that are done long since and for times without a connection.
@MainActor
final class Projects: ObservableObject {
    static let shared = Projects()
    @Published private(set) var known: [Int: Project] = [:]
    @Published private(set) var problems: [Int: String] = [:]
    private var loading: Set<Int> = []

    private func file(_ id: Int) -> URL { URL.applicationSupportDirectory.appending(path: "projects/\(id).json") }

    func load(_ id: Int) async {
        if known[id] == nil, let d = try? Data(contentsOf: file(id)) { known[id] = try? JSONDecoder().decode(Project.self, from: d) }
        if let p = known[id], -p.fetched.timeIntervalSinceNow < 24 * 3600 { return }
        guard loading.insert(id).inserted else { return }
        defer { loading.remove(id) }
        problems[id] = nil
        do {
            guard let p = Project(try await API.get("/project/\(id)") as? [String: Any] ?? [:]) else { problems[id] = "Folding@home has no description of this project."; return }
            known[id] = p
            try FileManager.default.createDirectory(at: file(id).deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(p).write(to: file(id), options: .atomic)
        } catch is CancellationError {
        } catch {
            logW("api", "project \(id): \(error.localizedDescription)")
            problems[id] = "The description can't be loaded now: \(error.localizedDescription)"
        }
    }
}

struct ProjectSection: View {
    let id: Int
    @ObservedObject private var projects = Projects.shared

    var body: some View {
        Section("Research project") {
            LabeledContent("Project", value: String(id)).task(id: id) { await projects.load(id) }
            if let p = projects.known[id] {
                LabeledContent("Cause", value: Project.causeName(p.cause))
                if !p.manager.isEmpty { LabeledContent("Managed by", value: p.manager) }
                if !p.institution.isEmpty { LabeledContent("Institution", value: p.institution) }
                if let i = p.picture.flatMap(UIImage.init(data:)) {
                    Image(uiImage: i).resizable().scaledToFit().clipShape(.rect(cornerRadius: 12))
                        .frame(maxWidth: min(i.size.width, 320), maxHeight: 240).frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                }
                if !p.description.isEmpty { Text(HTML.text(p.description)).font(.subheadline).textSelection(.enabled) }
                if !p.about.isEmpty {
                    DisclosureGroup("About the researchers") { Text(HTML.text(p.about)).font(.subheadline).textSelection(.enabled) }
                }
            } else if let why = projects.problems[id] {
                Text(why).font(.footnote).foregroundStyle(.secondary)
            } else {
                HStack { Text("Loading the description").foregroundStyle(.secondary); Spacer(); ProgressView() }
            }
        }
    }
}
