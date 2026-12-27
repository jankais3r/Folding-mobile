import SwiftUI

struct RootView: View {
    @AppStorage(Appearance.key) private var appearance = Appearance.system

    var body: some View {
        TabView {
            Tab("Fold", systemImage: "atom") { StatusView() }
            Tab("Work Units", systemImage: "square.stack.3d.up") { UnitsView() }
            Tab("Protein", systemImage: "cube.transparent") { ViewerView() }
            Tab("Leaderboard", systemImage: "trophy") { StatsView() }
            Tab("Settings", systemImage: "gearshape") { SettingsView() }
        }
        .tabBarMinimizeBehavior(.never)
        .background(WindowSource().aspectRatio(StatusPicture.size, contentMode: .fit))
        .background(Dimmer.Watch())
        .background(WindowStyle(style: appearance.style))
    }
}

// MARK: - Fold

struct StatusView: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var gpu = GPUFolding.shared

    var body: some View {
        NavigationStack {
            List {
                Section("Live Metrics") {
                    ForEach(e.load.kinds, id: \.kind.name) { k in LoadRow(name: k.kind.name + " cores", share: k.share, color: Color(uiColor: k.kind.color)) }
                    LoadRow(name: "GPU", share: GPUFolding.supported ? e.load.gpu : nil, color: .purple).disabled(!GPUFolding.supported)
                    LabeledContent("Battery", value: e.powerText)
                    VStack(alignment: .leading, spacing: 2) {
                        LabeledContent("Thermal state", value: Engine.thermalNames[e.thermal.rawValue].capitalized)
                        if let t = e.heatNote { Text(t).font(.caption).foregroundStyle(.orange) }
                    }
                    ForEach(e.speeds, id: \.name) { s in LabeledContent("\(s.name) folding speed") { Text(s.text).monospacedDigit() } }
                    if let points = e.pointsPerDay { LabeledContent("Estimated points per day") { Text(points).monospacedDigit() } }
                }
                if !e.late.isEmpty { LateSection() }
                if e.useCPU || e.coreState != .idle { cpu }
                if !GPUFolding.supported {
                    Section("GPU") {
                        FoldRow(state: "Not available", detail: GPUFolding.unsupportedText, folding: false) {
                            FoldButton(title: "Fold", symbol: "play.fill") {}
                        }.disabled(true)
                    }
                } else if e.useGPU || gpu.active { GPUSection() }
                if !e.useCPU && !e.foldsOnGPU {
                    Section { Text("Nothing folds: \(offText)").foregroundColor(.secondary) }
                }
                Section {
                    Text("Keep the app open and the device on a charger overnight" + (e.dimAfter > 0 ? " (the screen dims automatically after \(e.dimAfter) min). " : ". ") + (e.foldInBackground && Background.supported
                         ? "If you leave the app while it is folding, a Picture-in-Picture window appears and keeps it folding in the background. Closing that window or locking the screen stops folding."
                         : "Leaving the app or locking the screen stops folding" + (Background.supported ? "; to keep folding in the background, turn on \u{201C}Continue folding while backgrounded\u{201D} in Settings." : ".")) + (e.thermalManage ? " When the device gets hot, folding pauses until it has cooled down." : ""))
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("Folding@mobile")
            .toolbar {
                if e.foldInBackground && Background.supported && !e.speeds.isEmpty {
                    Button { Background.shared.open() } label: { Label("Open the window", systemImage: "pip.enter") }
                }
            }
        }
    }

    private var cpu: some View {
        let folding = e.coreState == .running && e.pauseText == nil, next = e.coreState == .idle ? e.nextUnit() : nil
        let request = e.coreState != .idle || next != nil ? "" : e.retries[.cpu]?.text ?? (e.requesting == .cpu ? e.netStatus : "")
        let nothing = e.coreState != .idle ? "" : unitText(.cpu, requests: e.requestsWork(.cpu) && e.whyNoRequest(.cpu) == nil)
        return Section("CPU") {
            FoldRow(state: e.coreState == .idle ? "Not folding" : e.pauseText != nil && e.coreState == .running ? "Paused" : e.coreState == .stopping ? "Saving checkpoint" : e.coreState.rawValue,
                    detail: !request.isEmpty ? request : !e.lastResult.isEmpty ? e.lastResult : next.map { "Next: \($0.prcg), \($0.statusText)" } ?? nothing, folding: folding) {
                switch e.coreState {
                case .idle:
                    if e.netBusy && !request.isEmpty { ProgressView() }
                    else { FoldButton(title: "Fold", symbol: "play.fill", prominent: true) { e.startFolding(userInitiated: true) } }
                case .stopping: ProgressView()
                default: FoldButton(title: "Pause", symbol: "pause.fill") { e.stop(reason: Engine.byUser) }
                }
            }
            if let u = e.activeUnit { UnitProgress(unit: u, pace: e.pace, paused: e.pauseText) }
            if let t = e.restartText { Text(t).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// When neither the CPU nor the GPU folds
private var offText: String { GPUFolding.supported ? "the CPU and the GPU are both off in Settings." : "the CPU is off in Settings." }

/// What happens on Fold when there is no unit
private func unitText(_ slot: FahNet.Slot, requests: Bool) -> String {
    requests ? "Will request a unit first" : Engine.shared.noUnit(slot)
}

private struct LoadRow: View {
    let name: String, share: Double?, color: Color
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 12) {
            Text(name).foregroundStyle(enabled ? .primary : .secondary)
            Spacer()
            ProgressView(value: min(1, share ?? 0)).tint(color).frame(width: 110)
            Text(Load.text(share)).monospacedDigit().foregroundColor(.secondary).frame(width: 48, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What the CPU or the GPU does, with a round button
private struct FoldRow<Control: View>: View {
    let state: String, detail: String, folding: Bool
    @ViewBuilder let control: Control
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "atom").font(.largeTitle).foregroundStyle(folding ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(state).font(.title3.weight(.semibold)).foregroundStyle(enabled ? .primary : .secondary)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            control.frame(minWidth: 44, minHeight: 44)
        }
        .padding(.vertical, 4)
    }
}

private struct FoldButton: View {
    let title: String, symbol: String
    var prominent = false
    let action: () -> Void
    var body: some View {
        let button = Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly).font(.title3).contentTransition(.symbolEffect(.replace)).frame(width: 28, height: 28)
        }.buttonBorderShape(.circle)
        if prominent { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.glass) }
    }
}

/// Units that would miss their deadline if the CPU and the GPU both fold on (Engine.late)
private struct LateSection: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var gpu = GPUFolding.shared

    private func line(_ slot: FahNet.Slot, _ u: WorkUnit?, _ pace: Pace) -> String? {
        guard e.late.contains(slot), let u, let due = u.deadline, let end = u.end(pace) else { return nil }
        return "The \(slot.rawValue.uppercased()) unit would be done \(formatDate(end)), but is due \(formatDate(due))."
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("Too slow for both", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                ForEach([line(.cpu, e.activeUnit, e.pace), line(.gpu, gpu.unit, gpu.pace)].compactMap { $0 }, id: \.self) { Text($0) }
                Text("This device isn't fast enough to fold on the CPU and the GPU at the same time. Fold on only one of them: the other one gets faster then.")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            HStack(spacing: 12) {
                Button { e.useGPU = false } label: { Text("Only CPU").frame(maxWidth: .infinity) }
                Button { e.useCPU = false } label: { Text("Only GPU").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.glass).controlSize(.large)
        } footer: { Text("You can turn both on again in Settings.") }
    }
}

private struct UnitProgress: View {
    let unit: WorkUnit, pace: Pace, paused: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(unit.prcg).font(.headline)
                Spacer()
                Text(String(format: "%.2f%%", pace.progress * 100)).font(.headline).monospacedDigit()
            }
            ProgressView(value: pace.progress)
            HStack {
                Text(unit.stepsText(at: pace.progress)).monospacedDigit()
                Spacer()
                if let paused { Text(paused).foregroundStyle(.orange) } else if let left = pace.left { Text("ETA " + formatDuration(left)).monospacedDigit() }
            }.font(.caption).foregroundStyle(.secondary)
            if let due = unit.deadline, !unit.finished {
                Text("Due \(formatDate(due))").font(.caption).foregroundStyle(unit.isLate(pace) ? .orange : .secondary)
            }
            if let saved = unit.savedText { Text(saved).font(.caption).foregroundStyle(.secondary) }
            Text(unit.lastLogLine).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(.vertical, 2)
    }
}

private struct GPUSection: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var gpu = GPUFolding.shared
    @ObservedObject private var windows = Windows.shared

    var body: some View {
        Section("GPU") {
            let next = gpu.state == .idle && !windows.used ? e.nextUnit(.gpu) : nil
            let requests = next == nil && !windows.used && e.requestsWork(.gpu) && e.whyNoRequest(.gpu) == nil
            FoldRow(state: gpu.state == .idle ? "Not folding" : gpu.stateText, detail: detail(next, requests), folding: gpu.state == .folding && !gpu.paused) {
                switch gpu.state {
                case .idle:
                    if requests && e.netBusy { ProgressView() }
                    else if next != nil || requests { FoldButton(title: "Fold", symbol: "play.fill", prominent: true) { e.startGPU() } }
                case .connecting: ProgressView()
                case .starting, .folding:
                    let user = gpu.holds.contains(.user)
                    FoldButton(title: user ? "Continue" : "Pause", symbol: user ? "play.fill" : "pause.fill", prominent: user) { gpu.hold(.user, !user) }
                }
            }
            if let u = gpu.unit, gpu.active { UnitProgress(unit: u, pace: gpu.pace, paused: gpu.holdText) }
            if next != nil || requests { LabeledContent("StikDebug", value: windows.attached ? "Attached" : "Not attached") }
        }
        if windows.needsHelp && !windows.attached { StikDebugHelp() }
    }

    private func detail(_ next: WorkUnit?, _ requests: Bool) -> String {
        if gpu.state == .idle && next == nil {
            if let r = e.retries[.gpu] { return r.text }
            if e.requesting == .gpu && !e.netStatus.isEmpty { return e.netStatus }
        }
        if !gpu.result.isEmpty { return gpu.result }
        guard gpu.state == .idle else { return gpu.active ? "" : gpu.unit?.prcg ?? "" }
        if windows.used { return "Close the app in the app switcher and open it from StikDebug to fold on the GPU." }
        return next.map { "Next: \($0.prcg), \($0.statusText)" } ?? unitText(.gpu, requests: requests)
    }
}

/// What to do when StikDebug can't be opened by its link
struct StikDebugHelp: View {
    var body: some View {
        Section("StikDebug can't be opened from here") {
            Text("1. Close this app in the app switcher.")
            Text("2. In StikDebug, hold your finger on Folding@mobile in the list of apps, choose Assign Script and pick universal.js. Once is enough.")
            Text("3. Tap Folding@mobile in that list. StikDebug starts this app and stays attached.")
            Text("4. Come back to this screen. It says \u{201C}StikDebug: attached\u{201D}, and Start works.")
        }
    }
}

func formatDuration(_ s: Double) -> String {
    guard s.isFinite, s > 0 else { return "-" }
    let t = Int(s)
    return t >= 3600 ? "\(t / 3600)h \(t % 3600 / 60)m" : "\(t / 60)m \(t % 60)s"
}

func formatDate(_ d: Date) -> String { d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()) }

// MARK: - Work units

struct UnitsView: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var gpu = GPUFolding.shared   // its progress
    @AppStorage(History.key) private var stored: Data?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if e.useCPU { RequestButton(slot: .cpu) }
                    if e.useGPU || !GPUFolding.supported { RequestButton(slot: .gpu) }
                    if !e.useCPU && !e.foldsOnGPU {
                        Text("Nothing can be requested: \(offText)").foregroundStyle(.secondary)
                    }
                    if pending > 0 {
                        Button { Task { await e.uploadPending() } } label: {
                            Label("Submit \(pending) completed unit\(pending == 1 ? "" : "s")", systemImage: "icloud.and.arrow.up")
                        }.disabled(e.netBusy)
                    }
                    if !e.netStatus.isEmpty {
                        HStack {
                            Text(e.netStatus).font(.caption).foregroundStyle(e.netBusy ? Color.secondary : .orange)
                            if e.netBusy { Spacer(); ProgressView() }
                        }
                    }
                } header: { Text("Folding@home") }
                Section {
                    ForEach(assigned) { u in
                        NavigationLink { UnitDetailView(unit: u) } label: { UnitRow(unit: e.current(u), folding: e.folding.first { $0.unit.id == u.id }.map { ($0.pace, $0.paused) }) }
                    }
                    if e.units.isEmpty { Text("No work units").foregroundStyle(.secondary) }
                } header: { Text("Currently assigned") }
                let history = History.entries(stored)
                if !history.isEmpty {
                    Section("History") {
                        ForEach(history) { h in
                            NavigationLink { PastUnitView(entry: h) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(h.title).font(.headline)
                                    Text(h.resultText + " " + formatDate(h.date)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                        .onDelete { rows in History.remove(rows.map { history[$0].id }) }
                    }
                }
            }
            .navigationTitle("Work Units")
        }
    }

    private var pending: Int { e.units.filter(\.canUpload).count }
    /// The CPU's first, in the order in which they are due
    private var assigned: [WorkUnit] {
        func order(_ u: WorkUnit) -> (String, Date, String) { (u.slot.rawValue, u.deadline ?? .distantFuture, u.id) }
        return e.units.sorted { order($0) < order($1) }
    }
}

private struct RequestButton: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var windows = Windows.shared
    let slot: FahNet.Slot
    var body: some View {
        let why = e.whyNoRequest(slot)
        VStack(alignment: .leading, spacing: 4) {
            Button { Task { await e.getWork(slot, thenFold: false) } } label: {
                Label("Request a \(slot.rawValue.uppercased()) work unit", systemImage: why == nil ? "icloud.and.arrow.down" : "icloud.slash")
                    .foregroundStyle(why == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(e.netBusy || why != nil)
            if let why {
                Text(why).font(.caption).foregroundStyle(.secondary)
            } else if let r = e.retries[slot] {
                HStack(alignment: .firstTextBaseline) {
                    Text(r.text).foregroundStyle(.orange)
                    Spacer()
                    Button("Cancel") { e.cancelRequest(slot) }.buttonStyle(.borderless)
                }.font(.caption)
            } else if slot == .gpu && windows.used {
                Text("It can fold after the app is closed and opened again from StikDebug.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct UnitRow: View {
    let unit: WorkUnit, folding: (pace: Pace, paused: Bool)?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(unit.title).font(.headline)
            if !unit.finished { ProgressView(value: unit.progress) }
            Text(unit.statusText).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            let due = unit.finished || unit.expired ? nil : unit.deadline
            if due != nil || folding != nil {
                HStack {
                    if let due { Text("Due \(formatDate(due))").foregroundStyle(folding.map { unit.isLate($0.pace) } == true ? .orange : .secondary) }
                    Spacer()
                    if let (pace, paused) = folding {
                        Text(paused ? "Paused" : pace.left.map { "ETA " + formatDuration($0) } ?? "Measuring").monospacedDigit().foregroundStyle(.secondary)
                    }
                }.font(.caption)
            }
        }
        .padding(.vertical, 2)
    }
}

extension WorkUnit {
    var title: String { prcg + (slot == .gpu ? " · GPU" : " · CPU") }
    var statusText: String {
        if finished {
            if !isNetwork { return "Completed · stays on this device, since it was not assigned to it" }
            if let failed { return "Failed: \(failed) · to be returned" }
            if needsCheck { return "Completed · to be checked on a PC" }
            return netState == "UPLOADED" ? "Submitted" : "Completed · ready to submit"
        }
        if !hasData { return "No wudata_01.dat" }
        if expired { return "Expired: its deadline has passed" }
        if let why = coreProblem { return "Can't run: \(why)" }
        return String(format: "%.1f%%", progress * 100) + (hasCheckpoint ? " · checkpoint" : "")
    }
}

struct UnitDetailView: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var gpu = GPUFolding.shared
    @Environment(\.dismiss) private var dismiss
    let listed: WorkUnit   // as it was when the page was opened
    @State private var confirmDelete = false

    init(unit: WorkUnit) { listed = unit }
    private var unit: WorkUnit { e.current(e.units.first { $0.id == listed.id } ?? listed) }
    private var returns: Bool { unit.isNetwork && !unit.finished && !unit.expired }

    var body: some View {
        let now = e.folding.first { $0.unit.id == unit.id }
        List {
            Section("Work unit") {
                LabeledContent("Unit", value: unit.title)
                LabeledContent("Status", value: unit.statusText)
                LabeledContent("Progress", value: String(format: "%.2f%% · ", unit.progress * 100) + unit.stepsText)
                if let now, let left = now.pace.left { LabeledContent("Time left", value: now.paused ? "Paused" : formatDuration(left)) }
                LabeledContent("Checkpoint", value: unit.savedText ?? (unit.hasCheckpoint ? "Yes" : "No"))
                LabeledContent("Core", value: unit.coreName)
                if let t = unit.terms { LabeledContent("Assigned", value: formatDate(t.requested)) }
                if let d = unit.deadline { LabeledContent("Deadline", value: formatDate(d)) }
                if let d = unit.completed { LabeledContent("Completed", value: formatDate(d)) }
            }
            if let t = unit.terms {
                Section("Points") {
                    LabeledContent("Base credit", value: Int(t.credit).formatted())
                    if unit.failed == nil, let points = unit.finished ? t.points(at: Date()) : now.flatMap({ unit.points($0.pace) }) {
                        LabeledContent("Estimated with bonus", value: Int(points).formatted())
                    }
                }
            }
            if unit.needsCheck { VerificationSection(unit: unit) }
            if let id = unit.project { ProjectSection(id: id) }
            Section {
                if unit.canUpload {
                    Button("Submit results") { Task { await e.upload(unit) } }.disabled(e.netBusy)
                }
                Button(returns ? "Return to server and delete" : "Delete work unit", role: .destructive) { confirmDelete = true }
                    .disabled(e.activeUnit?.id == unit.id || gpu.active && gpu.unit?.id == unit.id)
            }
        }
        .navigationTitle(unit.prcg)
        .onChange(of: e.units.contains { $0.id == listed.id }) { if !$1 { dismiss() } }   // submitted or deleted
        .confirmationDialog("Delete \(unit.prcg)?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                logI("units", "deleting \(unit.id)")
                Task { if returns { await e.dump(unit) } else { try? FileManager.default.removeItem(at: unit.dir); e.reload() } }
            }
        }
    }
}

/// A unit that this device is done with
private struct PastUnitView: View {
    @EnvironmentObject var e: Engine
    let entry: History.Entry
    @State private var credited = "Loading"

    var body: some View {
        List {
            Section("Work unit") {
                LabeledContent("Unit", value: entry.title)
                LabeledContent("Status", value: entry.resultText)
                if let n = entry.steps { LabeledContent("Steps", value: n.formatted()) }
                if let core = entry.core { LabeledContent("Core", value: core) }
                if let d = entry.assigned { LabeledContent("Assigned", value: formatDate(d)) }
                if let d = entry.completed { LabeledContent("Completed", value: formatDate(d)) }
                LabeledContent(entry.accepted ? "Submitted" : entry.expired ? "Removed" : "Returned", value: formatDate(entry.date))
            }
            if entry.accepted {
                Section {
                    if let c = entry.credit { LabeledContent("Base credit", value: Int(c).formatted()) }
                    if let p = entry.points { LabeledContent("Estimated with bonus", value: Int(p).formatted()) }
                    LabeledContent("Credited", value: credited)
                } header: { Text("Points") } footer: { Text("Folding@home's statistics can take some hours to show the credited points.") }
            }
            if let id = entry.numbers?.first { ProjectSection(id: id) }
        }
        .navigationTitle(entry.prcg)
        .task {
            guard entry.accepted, let n = entry.numbers else { return }
            do { credited = try await API.credit(n, user: entry.user ?? e.account.user)?.formatted() ?? "Not listed yet" }
            catch { credited = "Can't be loaded now" }
        }
    }
}

// MARK: - Logs

/// What the Logs page can show
private enum LogKind: String, CaseIterable, Identifiable {
    case all = "All", app = "App", cpu = "CPU core", gpu = "GPU core", openMM = "OpenMM", wine = "Wine", openCL = "OpenCL"
    var id: Self { self }

    static let available: [LogKind] = GPUFolding.supported ? allCases : [.all, .app, .cpu]

    /// Since the app was started. What comes from other files has the time at which the app read it, within two seconds.
    func lines(_ log: Log) -> [Log.Line] {
        switch self {
        case .all: return (log.lines + log.others.values.joined()).sorted { $0.id < $1.id }
        case .app: return log.lines.filter { $0.category != CoreLog.cpu && $0.category != CoreLog.gpu }
        case .cpu: return log.lines.filter { $0.category == CoreLog.cpu }
        case .gpu: return log.lines.filter { $0.category == CoreLog.gpu }
        case .openMM: return log.others[CoreLog.openMM] ?? []
        case .wine: return log.others[CoreLog.wine] ?? []
        case .openCL: return log.others[CoreLog.openCL] ?? []
        }
    }
    /// Shown while there are none: what is left of the last run
    var file: URL? {
        switch self {
        case .all, .app, .cpu: return nil
        case .gpu: return Paths.logs.appendingPathComponent("core.log")
        case .openMM: return Paths.logs.appendingPathComponent("core-science.log")
        case .wine: return Windows.shared.log
        case .openCL: return MetalCL.log
        }
    }
}

struct LogView: View {
    @EnvironmentObject var log: Log
    @State private var kind = LogKind.all
    @State private var tail: [String] = []   // of the kind's file
    @State private var follows = true        // the newest line, until the user scrolls away from it

    var body: some View {
        let lines = kind.lines(log)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !lines.isEmpty {
                        ForEach(lines) { l in
                            row("\(timeString(l.date)) \(l.level.tag) [\(l.category)] \(l.text)",
                                l.level == .error ? .red : l.level == .warning ? .orange : l.level == .debug ? .secondary : .primary)
                        }
                    } else {
                        ForEach(Array(tail.enumerated()), id: \.offset) { _, l in row(l, .primary) }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
            }
            .onScrollPhaseChange { _, phase, context in
                let g = context.geometry
                if phase == .idle { follows = g.bounds.maxY - g.contentInsets.bottom >= g.contentSize.height - 100 }
                else if phase == .interacting { follows = false }
            }
            .overlay { if lines.isEmpty && tail.isEmpty { ContentUnavailableView("Nothing yet", systemImage: "text.alignleft") } }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: lines.last?.id) { if follows { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: tail) { if follows { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: kind) { follows = true; proxy.scrollTo("end", anchor: .bottom) }
        }
        .safeAreaBar(edge: .top) { filters }
        .task(id: kind) {
            tail = []
            guard let file = kind.file else { return }
            let text = await Task.detached { WorkUnit.tail(file, bytes: 100_000) ?? "" }.value
            if !Task.isCancelled { tail = text.split(whereSeparator: \.isNewline).map(String.init) }
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { ShareLink(items: log.allLogFiles()) { Image(systemName: "square.and.arrow.up") } }
        }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(LogKind.available) { k in
                    let button = Button(k.rawValue) { kind = k }.controlSize(.small).accessibilityAddTraits(k == kind ? .isSelected : [])
                    if k == kind { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.glass) }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }

    private func row(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, design: .monospaced))
            .lineSpacing(0)
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    static let timeFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    func timeString(_ d: Date) -> String { Self.timeFormatter.string(from: d) }
}

// MARK: - Settings

private struct HardwareToggle: View {
    let name: String, detail: String
    @Binding var on: Bool
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Toggle(isOn: $on) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(enabled ? .primary : .secondary)
                Text(detail).font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var e: Engine
    @ObservedObject private var background = Background.shared
    @AppStorage(Appearance.key) private var appearance = Appearance.system
    @AppStorage(CoreVersions.key) private var seenCores: Data?
    @AppStorage(Verification.key) private var verifiedCores: Data?

    var body: some View {
        // SwiftUI draws a row again only if something that was passed to it has changed.
        let seen = CoreVersions.seen(seenCores), verified = Verification.all(verifiedCores)
        NavigationStack {
            Form {
                Section("Account") {
                    NavigationLink { AccountView() } label: {
                        LabeledContent("Folding@home", value: e.account.isSet ? "\(e.account.user) · team \(e.account.team)" : "Not set")
                    }
                }
                Section {
                    Toggle("Automatically request new WUs", isOn: $e.autoGetWork)
                    Toggle("Automatically submit completed WUs", isOn: $e.autoUpload)
                } header: { Text("Work units") } footer: {
                    Text("New CPU and GPU work units are requested according to the backends enabled under Resource usage, and only once the last unit of the given type is completed.")
                }
                Section {
                    Toggle("Only fold while charging", isOn: $e.onlyWhileCharging)
                    Toggle("Start automatically when charging", isOn: $e.autoFold)
                    Picker("Dim screen after", selection: $e.dimAfter) {
                        Text("Never").tag(0)
                        ForEach(Dimmer.choices, id: \.self) { m in Text("\(m) min").tag(m) }
                    }
                    Toggle("Show metrics when dimmed", isOn: $e.dimMetrics).disabled(e.dimAfter == 0)
                    Toggle("Continue folding while backgrounded", isOn: $e.foldInBackground).disabled(!Background.supported)
                    if e.foldInBackground && GPUFolding.supported { LabeledContent("GPU in the background", value: background.gpuText) }
                } header: { Text("Scheduling") } footer: { Text("While the app is folding, the screen stays on, because locking it would stop folding. When dimmed, the screen is black; tap it to wake it up. " + backgroundFooter) }
                Section {
                    HardwareToggle(name: Hardware.cpu, detail: Hardware.cores, on: $e.useCPU)
                    Picker("CPU folding utilization", selection: $e.powerSetting) {
                        ForEach(Engine.powerChoices, id: \.self) { s in Text("\(s)%").tag(s) }
                    }.pickerStyle(.navigationLink).disabled(!e.useCPU)
                    Toggle("Ask for smaller CPU units", isOn: $e.smallUnits).disabled(!e.useCPU)
                    HardwareToggle(name: Hardware.gpu, detail: GPUFolding.supported ? "Folds as an Intel Arc Pro B50" : GPUFolding.unsupportedText,
                                   on: GPUFolding.supported ? $e.useGPU : .constant(false)).disabled(!GPUFolding.supported)
                    Picker("GPU folding utilization", selection: $e.gpuPowerSetting) {
                        ForEach(Engine.powerChoices, id: \.self) { s in Text("\(s)%").tag(s) }
                    }.pickerStyle(.navigationLink).disabled(!e.foldsOnGPU)
                    Toggle("Slow down when hot", isOn: $e.thermalManage)
                    if e.thermalManage {
                        Picker("Slow down at", selection: $e.hotLevel) {
                            Text("Serious").tag(2); Text("Critical").tag(3)
                        }
                    }
                    LabeledContent("Game Mode", value: gameModeText)
                } header: { Text("Resource usage") } footer: {
                    Text(powerFooter)
                }
                Section {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases, id: \.self) { a in Text(a.rawValue).tag(a) }
                    }
                }
                Section("Tools") {
                    NavigationLink("Logs") { LogView() }
                }
                Section {
                    ForEach(CoreInfo.cpu + CoreInfo.gpu, id: \.type) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            LabeledContent("Core \(c.name)", value: c.version)
                            let (status, text) = CoreVersions.status(c, seen)
                            Text(text).font(.caption).foregroundColor(status == .current ? .green : status == .outdated ? .red : .secondary)
                            let passed = Verification.passed("\(c.name) \(c.version)", verified)
                            Text(passed.map { "Matched a PC's results · confirmed \($0.date.formatted(date: .abbreviated, time: .omitted))" } ?? "Not compared with a PC yet")
                                .font(.caption).foregroundColor(passed == nil ? .secondary : .green)
                        }
                    }
                    ForEach(CoreVersions.missing(seen), id: \.url) { m in
                        Text("Assigned but not in this build: \(CoreInfo.path(ofURL: m.url))").font(.caption).foregroundColor(.orange)
                    }
                    if let err = CoreBridge.shared.loadError { Text(err).font(.caption).foregroundColor(.red) }
                } header: { Text("Cores") } footer: {
                    Text("The version of a core is checked with each work unit that is assigned for it. Work for a core this build doesn't have, or for a newer version of one, is returned to the server right away and never computed. The first unit that each core completes has to be calculated again on a Windows PC, with the same result, before the app submits the core's results.")
                }
                Section("About") {
                    LabeledContent("Version", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"))")
                    Text("Unofficial iOS port based on fah-client-bastet (GPL-3.0-or-later).")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }

    var backgroundFooter: String {
        guard Background.supported else { return "Picture-in-Picture isn't available on this device, so folding stops when the app leaves the screen." }
        return (e.foldInBackground ? "A" : "With \u{201C}Continue folding while backgrounded\u{201D} turned on, a") + " Picture-in-Picture window with the folding metrics opens when you leave the app; closing the window stops folding. iOS limits what an app may do in the background: the CPU unit runs slower"
            + (background.careful ? " (even slower since iOS closed the app last time; turn the switch off and on to try full speed again)" : "")
            + (!GPUFolding.supported ? "." : ", and the first time you leave the app after starting it, the GPU unit pauses for a moment while the app checks that iOS permits GPU work in the background.")
    }

    /// Game Mode is requested at build time (Info.plist); iOS turns it on while the app is
    /// open full screen and shows a notice. Apps cannot switch it themselves.
    var gameModeText: String {
        let requested = Bundle.main.object(forInfoDictionaryKey: "GCSupportsGameMode") as? Bool ?? false
        return requested ? "Requested" : "Off in this build"
    }

    var powerFooter: String {
        let hasGPU = GPUFolding.supported
        var t = "Folding utilization is the share of the time that a processor may work. The CPU core uses all \(Hardware.cores)"
            + (hasGPU ? "; next to a GPU unit it uses two fewer, and the \(Hardware.kinds[0].name.lowercased()) cores first. " : ". ")
        t += "Folding@home chooses CPU units by the number of cores and keeps some projects for devices with at least 6. With \u{201C}Ask for smaller CPU units\u{201D} on, the app asks as a device with \(Engine.fewCores) cores, but still folds with all it has. "
        if e.thermalManage {
            t += "When the device gets \(Engine.thermalNames[e.hotLevel].capitalized), folding pauses until it has cooled down to Fair. "
                + (hasGPU ? "What was folding then, the CPU, the GPU or both, continues" : "It then continues") + " 5% lower, but not below \(Engine.minPower)%, until you change a setting here or start the app again. "
        } else {
            t += "With \u{201C}Slow down when hot\u{201D} off, the app never pauses for heat; iOS alone handles it. "
        }
        return t + (gameModeText.hasPrefix("Off") ? "" : "Game Mode: while the app is open full screen, iOS gives it priority over background work; you can turn it off in Control Center.")
    }
}
