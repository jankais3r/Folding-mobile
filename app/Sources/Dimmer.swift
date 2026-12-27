import SwiftUI

/// Makes the screen black some time after the last touch, with a window over everything else, while the app keeps iOS from
/// locking it (Engine.applyIdleTimer). The metrics on it change their place now and then, so that they don't burn in.
final class Dimmer {
    static let shared = Dimmer()
    static let choices = [1, 2, 5, 10, 15, 30]   // minutes
    static let refresh = 10.0                    // seconds

    private weak var main: UIWindow?
    private var window: UIWindow?
    private var touched = ProcessInfo.processInfo.systemUptime

    func touch() { touched = ProcessInfo.processInfo.systemUptime }

    /// Every two seconds, from Engine
    func tick() {
        guard window == nil else { return }
        let app = UIApplication.shared, after = Engine.shared.dimAfter
        guard app.isIdleTimerDisabled, app.applicationState == .active, after > 0 else { return touch() }
        guard ProcessInfo.processInfo.systemUptime - touched >= Double(after) * 60, let main, let scene = main.windowScene else { return }
        main.endEditing(true)
        let w = UIWindow(windowScene: scene)
        w.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
        w.backgroundColor = .black
        w.rootViewController = UIHostingController(rootView: DimmedView(metrics: Engine.shared.dimMetrics) { Dimmer.shared.wake() })
        w.makeKeyAndVisible()   // the key window decides about the status bar
        window = w
        logD("app", "screen dimmed")
    }

    func wake() {
        touch()
        guard let w = window else { return }
        window = nil
        w.isHidden = true
        main?.makeKey()
        logD("app", "screen woken")
    }

    /// Goes into the app's own window and sees all touches there, without taking any.
    struct Watch: UIViewRepresentable {
        final class Host: UIView, UIGestureRecognizerDelegate {
            private lazy var watcher: UITapGestureRecognizer = {
                let r = UITapGestureRecognizer()
                r.delegate = self
                return r
            }()
            override func didMoveToWindow() {
                super.didMoveToWindow()
                guard let window else { return }
                Dimmer.shared.main = window
                window.addGestureRecognizer(watcher)
            }
            func gestureRecognizer(_ r: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                Dimmer.shared.touch()
                return false
            }
        }
        func makeUIView(context: Context) -> Host {
            let v = Host()
            v.isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(forName: UITextField.textDidChangeNotification, object: nil, queue: .main) { _ in Dimmer.shared.touch() }   // the keyboard has a window of its own
            return v
        }
        func updateUIView(_ v: Host, context: Context) {}
    }
}

private struct DimmedView: View {
    let metrics: Bool, wake: () -> Void
    @State private var now = Metrics()
    @State private var place = UnitPoint.center

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .gesture(DragGesture(minimumDistance: 0).onEnded { _ in wake() })   // any touch
                .accessibilityLabel("The screen is dimmed")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { wake() }
            if metrics { Floating(place: place) { MetricsPanel(now: now) }.padding(12).allowsHitTesting(false) }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task {
            while metrics && !Task.isCancelled {
                now = Metrics()
                place = Self.elsewhere(than: place)
                try? await Task.sleep(for: .seconds(Dimmer.refresh))
            }
        }
    }

    /// Anywhere on the screen, but clearly somewhere else
    private static func elsewhere(than old: UnitPoint) -> UnitPoint {
        while true {
            let p = UnitPoint(x: .random(in: 0...1), y: .random(in: 0...1))
            if abs(p.y - old.y) > 0.15 { return p }
        }
    }
}

/// Puts a view at a place of the free space around it.
private struct Floating: Layout {
    let place: UnitPoint
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for v in subviews {
            let size = v.sizeThatFits(ProposedViewSize(bounds.size))
            v.place(at: CGPoint(x: bounds.minX + max(0, bounds.width - size.width) * place.x, y: bounds.minY + max(0, bounds.height - size.height) * place.y),
                    proposal: ProposedViewSize(size))
        }
    }
}

/// What the panel shows, as it was when this was made
private struct Metrics {
    struct Unit: Identifiable { let id: String, title: String, progress: Double, left: String }
    let rows = Background.shared.rows, power = Engine.shared.powerText
    let units: [Unit] = {
        Engine.shared.folding.map { u, pace, paused in
            Unit(id: u.id, title: u.title, progress: pace.progress, left: paused ? "Paused" : pace.left.map { "ETA " + formatDuration($0) } ?? "")
        }
    }()
}

private struct MetricsPanel: View {
    let now: Metrics

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 5) {
                ForEach(now.rows, id: \.name) { r in line(r.name, r.text) }
                line("Battery", now.power)
            }
            ForEach(now.units) { u in
                VStack(spacing: 5) {
                    line(u.title, String(format: "%.2f%%", u.progress * 100))
                    Capsule().fill(.white.opacity(0.1)).frame(height: 4)
                        .overlay(alignment: .leading) { GeometryReader { g in Capsule().fill(.white.opacity(0.35)).frame(width: g.size.width * min(1, u.progress)) } }
                    if !u.left.isEmpty { Text(u.left).font(.caption).foregroundStyle(.white.opacity(0.3)).frame(maxWidth: .infinity, alignment: .trailing) }
                }
            }
            if now.units.isEmpty { Text("Nothing folds").foregroundStyle(.white.opacity(0.3)) }
        }
        .font(.footnote).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .padding(14)
        .frame(width: 290)
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.1)) }
    }

    private func line(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.white.opacity(0.3))
            Spacer(minLength: 8)
            Text(value).foregroundStyle(.white.opacity(0.45))
        }
    }
}
