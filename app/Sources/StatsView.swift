import SwiftUI

/// Leaderboard standing of the user and the team (api.foldingathome.org, the stats site's API)
struct StatsView: View {
    @EnvironmentObject var e: Engine
    @StateObject private var m = StatsModel()
    @State private var byWUs = false

    var body: some View {
        NavigationStack {
            List {
                if !e.account.isSet {
                    Section { Text("Set your user name in Settings > Account to see your standing.").foregroundColor(.secondary) }
                }
                if let err = m.error { Section { Text(err).font(.footnote).foregroundColor(.red) } }
                if let u = m.user {
                    Section("You: \(u.name)") {
                        LabeledContent("Points", value: fmt(u.score))
                        LabeledContent("Work units", value: fmt(u.wus))
                        LabeledContent("Rank", value: u.rank.map { "\(fmt($0)) of \(fmt(m.totalUsers ?? 0))" } ?? "-")
                        if let a = u.active7 { LabeledContent("Active clients (7 days)", value: "\(a)") }
                        if let l = u.last { LabeledContent("Last work unit", value: l) }
                        if let tc = u.teamContrib {
                            LabeledContent("Points for team \(String(e.account.team))", value: fmt(tc.score))
                            LabeledContent("Work units for team", value: fmt(tc.wus))
                            if let r = tc.rank { LabeledContent("Rank in team", value: fmt(r)) }
                        }
                    }
                }
                if let t = m.team {
                    Section("Team \(String(t.id)): \(t.name)") {
                        LabeledContent("Points", value: fmt(t.score))
                        LabeledContent("Work units", value: fmt(t.wus))
                        LabeledContent("Rank", value: t.rank.map { fmt($0) } ?? "-")
                    }
                }
                if !m.members.isEmpty {
                    let sorted = m.members.sorted { byWUs ? ($0.wus, $0.score) > ($1.wus, $1.score) : ($0.score, $0.wus) > ($1.score, $1.wus) }
                    let top = max(1, sorted.first.map { byWUs ? $0.wus : $0.score } ?? 1)
                    Section {
                        Picker("Sort by", selection: $byWUs) {
                            Text("Points").tag(false); Text("Work units").tag(true)
                        }.pickerStyle(.segmented)
                        ForEach(Array(sorted.prefix(25).enumerated()), id: \.offset) { i, r in
                            let v = byWUs ? r.wus : r.score
                            MemberRow(rank: i + 1, name: r.name, value: fmt(v),
                                      fraction: Double(v) / Double(top),
                                      me: r.name.lowercased() == e.account.user.lowercased())
                        }
                        if let me = sorted.firstIndex(where: { $0.name.lowercased() == e.account.user.lowercased() }), me >= 25 {
                            Text("You are #\(me + 1) of \(sorted.count) in the team").font(.caption)
                        }
                    } header: { Text("Top team members") }
                    .animation(.spring(response: 0.45, dampingFraction: 0.85), value: byWUs)
                }
                if let d = m.updated {
                    Section { Text("Updated \(d.formatted(date: .omitted, time: .shortened)). Stats update about every few hours on the server.").font(.caption).foregroundColor(.secondary) }
                }
            }
            .navigationTitle("Leaderboard")
            .toolbar { Button { Task { await m.load(e.account) } } label: { Image(systemName: "arrow.clockwise") }.disabled(m.loading) }
            .overlay { if m.loading && m.user == nil && m.team == nil { ProgressView() } }
            .refreshable { await m.load(e.account) }
            .task(id: e.account) { await m.load(e.account) }
        }
    }

    func fmt(_ v: Int) -> String { v.formatted(.number) }
}

/// A team member with a rounded bar under the name
struct MemberRow: View {
    let rank: Int
    let name: String
    let value: String
    let fraction: Double
    let me: Bool

    var tint: Color { me ? .orange : .accentColor }
    var medal: Color? {
        switch rank {
        case 1: return Color(red: 0.95, green: 0.72, blue: 0.1)
        case 2: return Color(white: 0.62)
        case 3: return Color(red: 0.76, green: 0.48, blue: 0.27)
        default: return nil
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("\(rank)")
                .font(.footnote.weight(.semibold)).monospacedDigit()
                .foregroundColor(medal == nil ? .secondary : .white)
                .frame(width: 28, height: 28)
                .background(Circle().fill(medal ?? Color(uiColor: .tertiarySystemFill)))
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).font(.body.weight(me ? .semibold : .regular)).lineLimit(1)
                    if me {
                        Text("You").font(.caption2.weight(.bold)).foregroundColor(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.15)))
                    }
                    Spacer(minLength: 8)
                    Text(value).font(.subheadline).monospacedDigit().foregroundColor(.secondary)
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(uiColor: .systemFill))
                        Capsule().fill(tint.gradient)
                            .frame(width: max(6, g.size.width * CGFloat(min(1, max(0, fraction)))))
                    }
                }
                .frame(height: 6)
            }
        }
        .padding(.vertical, 4)
    }
}

@MainActor
final class StatsModel: ObservableObject {
    struct Contrib { var score: Int; var wus: Int; var rank: Int? }
    struct User { var name: String; var score: Int; var wus: Int; var rank: Int?; var active7: Int?; var last: String?; var teamContrib: Contrib? }
    struct Team { var id: Int; var name: String; var score: Int; var wus: Int; var rank: Int? }
    struct Member { var name: String; var score: Int; var wus: Int }

    @Published var user: User?
    @Published var team: Team?
    @Published var members: [Member] = []
    @Published var totalUsers: Int?
    @Published var error: String?
    @Published var loading = false
    @Published var updated: Date?

    func load(_ a: Account) async {
        guard a.isSet, !loading else { return }
        loading = true; error = nil
        defer { loading = false }
        var errs: [String] = []
        let name = a.user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? a.user
        do {
            let u = try await API.get("/user/\(name)") as? [String: Any] ?? [:]
            var contrib: Contrib?
            if let teams = u["teams"] as? [[String: Any]], let t = teams.first(where: { API.int($0["team"]) == a.team }) {
                contrib = Contrib(score: API.int(t["score"]) ?? 0, wus: API.int(t["wus"]) ?? 0, rank: API.int(t["rank"]))
            }
            user = User(name: u["name"] as? String ?? a.user, score: API.int(u["score"]) ?? 0, wus: API.int(u["wus"]) ?? 0,
                        rank: API.int(u["rank"]), active7: API.int(u["active_7"]), last: u["last"] as? String, teamContrib: contrib)
            totalUsers = API.int(u["users"])
        } catch { errs.append("User \(a.user): \(error.localizedDescription)"); user = nil }
        if a.team > 0 {
            do {
                let t = try await API.get("/team/\(a.team)") as? [String: Any] ?? [:]
                team = Team(id: a.team, name: t["name"] as? String ?? "?", score: API.int(t["score"]) ?? 0,
                            wus: API.int(t["wus"]) ?? 0, rank: API.int(t["rank"]))
            } catch { errs.append("Team \(a.team): \(error.localizedDescription)"); team = nil }
            do {
                // [[name, id, rank, score, wus] header, rows...]
                let rows = try await API.get("/team/\(a.team)/members") as? [[Any]] ?? []
                if let head = rows.first as? [String], let ni = head.firstIndex(of: "name"), let si = head.firstIndex(of: "score") {
                    let wi = head.firstIndex(of: "wus")
                    members = rows.dropFirst().compactMap { r in
                        guard r.count > max(ni, si), let n = r[ni] as? String else { return nil }
                        return Member(name: n, score: API.int(r[si]) ?? 0, wus: wi.flatMap { $0 < r.count ? API.int(r[$0]) : nil } ?? 0)
                    }
                }
            } catch { logW("stats", "team members: \(error.localizedDescription)"); members = [] }
        } else { team = nil; members = [] }
        error = errs.isEmpty ? nil : errs.joined(separator: "\n")
        updated = Date()
        logI("stats", "leaderboard refreshed\(errs.isEmpty ? "" : " with errors: \(errs.joined(separator: "; "))")")
    }
}
