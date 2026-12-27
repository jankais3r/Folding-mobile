import AVKit
import Metal
import SwiftUI

/// Goes on folding while another app is on the screen (Settings: Continue folding while backgrounded).
///
/// iOS suspends an app soon after it has left the screen, but not while it shows a picture in picture. So the app
/// opens one, with how the folding is going (StatusPicture). That keeps the app running, with two limits:
/// - The GPU. Apple's documentation says that iOS refuses it in the background, except on devices that offer it to a
///   GPUTask. An iPhone 17 Pro with iOS 27.3 doesn't offer that, and lets the GPU work as long as the window is open.
///   So the app starts the task where there is one, and tests the GPU itself: the first time that the app leaves the
///   screen after its start, a GPU unit is paused, and goes on once iOS has let tiny pieces of other GPU work through
///   for a moment. If none of them was refused, the unit isn't paused the next times.
/// - The CPU. iOS ends an app in the background when it uses too much of it (see cpuLimit).
final class Background: NSObject, ObservableObject {
    static let shared = Background()

    enum Window { case closed, opening, open, closing }
    enum GPU { case untried, allowed, refused }

    @Published private(set) var window = Window.closed
    /// What iOS does with GPU work since the app has left the screen, and what it did the last time
    @Published private(set) var gpu = GPU.untried
    @Published private(set) var worked = UserDefaults.standard.object(forKey: "backgroundGPU") as? Bool {
        didSet { UserDefaults.standard.set(worked, forKey: "backgroundGPU") }
    }
    /// Paused with the window's button
    @Published private(set) var paused = false
    private(set) var away = false
    let layer = AVSampleBufferDisplayLayer()

    static let supported = AVPictureInPictureController.isPictureInPictureSupported()
    private var controller: AVPictureInPictureController?
    private var engine: Engine { .shared }
    private var units: GPUFolding { .shared }
    private var on: Bool { Self.supported && engine.foldInBackground }
    private var folding: Bool { engine.cpuFolding || units.active && units.holds.isDisjoint(with: [.user, .off]) }
    private var left = Date(), lastFolding = Date.distantPast
    private var waiting: ((Bool) -> Void)?
    private var grace = UIBackgroundTaskIdentifier.invalid

    // MARK: Every two seconds, from Engine

    func tick() {
        if folding || engine.gettingWork { lastFolding = Date() }
        let ready = on && folding
        if ready { prepare() }
        if controller?.canStartPictureInPictureAutomaticallyFromInline != ready {
            controller?.canStartPictureInPictureAutomaticallyFromInline = ready
            controller?.invalidatePlaybackState()
        }
        if ready || window != .closed { draw() }
        askForGPU()
        if away && window == .open {
            tryGPU()
            remember()
            // Between two units there may be nothing to fold for a moment.
            if -lastFolding.timeIntervalSinceNow > 60 {
                logI("bg", "nothing left to fold: closing the window")
                controller?.stopPictureInPicture()
            }
        }
    }

    private func prepare() {
        guard controller == nil else { return }
        do {   // iOS shows no window for an app without it. The app makes no sound and leaves that of others alone.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { logW("bg", "audio session: \(error.localizedDescription)") }
        let c = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        c.delegate = self
        c.requiresLinearPlayback = true   // no buttons to skip
        controller = c
        logI("bg", "window ready; background GPU: \(gpuText); GPU task: \(offer)")
    }

    /// The button on the Fold screen, for when iOS doesn't open the window by itself
    func open() {
        prepare()
        draw()
        controller?.startPictureInPicture()
    }

    private func draw() {
        let r = layer.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        if let frame = StatusPicture.draw(rows, light: Appearance.isLight) { r.enqueue(frame) }
    }

    /// How the folding is going, for the window and for the dimmed screen
    var rows: [StatusPicture.Row] {
        let l = engine.load
        func bar(_ name: String, _ share: Double?, _ color: UIColor) -> StatusPicture.Row { .init(name: name, text: Load.text(share), share: share ?? 0, color: color) }
        var r = l.kinds.map { bar($0.kind.name + " cores", $0.share, $0.kind.color) }
        if GPUFolding.supported { r.append(bar("GPU", l.gpu, .systemPurple)) }
        r.append(.init(name: "Thermal state", text: Engine.thermalNames[engine.thermal.rawValue].capitalized, color: StatusPicture.heat[engine.thermal.rawValue]))
        for s in engine.speeds { r.append(.init(name: s.name + " speed", text: s.text)) }
        return r
    }

    // MARK: Leaving and coming back

    /// The app has left the screen. Calls back with whether it can keep running, at the latest after three seconds.
    func leave(_ done: @escaping (Bool) -> Void) {
        away = true
        left = Date()
        if units.active { gpu = foldsOn ? .allowed : .untried }
        (began, fine, failures, wavered) = (nil, nil, 0, false)
        guard on && folding, let c = controller else { return done(false) }
        beginGrace()
        waiting = done
        if window == .open { DispatchQueue.main.async { self.tryGPU() }; return decide(true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {   // if iOS hasn't, though it was asked to
            if self.away && self.window == .closed { c.startPictureInPicture() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.decide(self.window == .open) }
    }

    private func decide(_ stays: Bool) {
        guard let done = waiting else { return }
        waiting = nil
        if !stays { logW("bg", "the window did not open") }
        done(stays)
        endGrace()
    }

    func comeBack() {
        guard away else { return }
        away = false
        taskFailed = false
        forget()
        decide(true)
        if window == .open || window == .opening { controller?.stopPictureInPicture() }
        pause(false)
        engine.applyCpuLimit()
    }

    private func pause(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        logI("bg", p ? "paused in the window" : "no longer paused in the window")
        units.hold(.window, p)
        engine.applyPause()
        controller?.invalidatePlaybackState()
    }

    private func beginGrace() {
        guard grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "window") { self.endGrace() }
    }
    private func endGrace() {
        if grace != .invalid { UIApplication.shared.endBackgroundTask(grace); grace = .invalid }
    }

    // MARK: GPU

    var gpuText: String { worked.map { $0 ? "Works" : "Refused by iOS last time" } ?? "Not tried yet" }

    /// Whether iOS has a task for it, for the log
    var offer: String { GPUTask.offered ? "offered" : "not offered on this device" }

    /// iOS shows the task to the user, who can end it there. It turns it down if the app's signature lacks the entitlement.
    private func askForGPU() {
        guard on, units.active, folding, GPUTask.offered else { return GPUTask.end() }
        if away || taskFailed { return GPUTask.progress(units.pace.progress, subtitle: units.speedText ?? "Folding") }
        let why = GPUTask.start("Folding \(units.unit?.prcg ?? "a GPU unit")", started: { logI("bg", "iOS runs the GPU task") }, ended: {
            logI("bg", "the GPU task was ended")
            self.taskFailed = true
            if self.away { self.refuse("the GPU task was ended") }
        })
        if let why = why { taskFailed = true; logW("bg", "no GPU task: \(why)") }
        GPUTask.progress(units.pace.progress, subtitle: units.speedText ?? "Folding")
    }
    private var taskFailed = false

    private static let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
    private var trying = false                  // until the next one is due
    private var began: Date?, fine: Date?       // when the tries began, and since when all of them have gone through
    private var failures = 0, wavered = false   // it had gone well for `short` before one failed
    private var confirmed = false               // since the app was started: iOS has refused none of the tries
    static let short = 0.5, long = 3.0          // seconds

    /// Whether a unit needs no pause when the app leaves the screen now
    var foldsOn: Bool { confirmed && window == .open }

    /// On this version of iOS all has gone well before, so that a short test will do.
    private var steady: Bool {
        get { UserDefaults.standard.string(forKey: "backgroundGPUSteady") == UIDevice.current.systemVersion }
        set { UserDefaults.standard.set(newValue ? UIDevice.current.systemVersion : nil, forKey: "backgroundGPUSteady") }
    }

    /// Whether iOS lets the GPU work now that the app has left the screen, asked ten times a second with work that nothing
    /// depends on. The unit waits until that has gone well for three seconds, or half a second once it is known to stay so:
    /// one refused piece of its own work would send it back to its last checkpoint. The tries go on for some seconds after that.
    private func tryGPU() {
        guard away, window == .open, units.active, gpu != .refused, !trying else { return }
        let start = began ?? Date()
        began = start
        guard gpu == .untried || -start.timeIntervalSinceNow < Self.long + 1 else { return }
        guard let b = Self.queue?.makeCommandBuffer(), let e = b.makeBlitCommandEncoder(),
              let m = b.device.makeBuffer(length: 4096, options: .storageModePrivate) else { return }
        e.fill(buffer: m, range: 0..<4096, value: 1)
        e.endEncoding()
        trying = true
        b.addCompletedHandler { b in
            let error = b.status == .completed ? nil : b.error?.localizedDescription ?? "status \(b.status.rawValue)"
            DispatchQueue.main.async {
                if self.away && self.gpu != .refused { self.tried(error) }
                // Not many failures: iOS ignores an app after too many.
                DispatchQueue.main.asyncAfter(deadline: .now() + (error == nil ? 0.1 : 1)) {
                    self.trying = false
                    self.tryGPU()
                }
            }
        }
        b.commit()
    }

    private func tried(_ error: String?) {
        if let error {
            if let f = fine, -f.timeIntervalSinceNow >= Self.short { wavered = true; steady = false }
            fine = nil
            failures += 1
            confirmed = false
            if gpu == .allowed { gpu = .untried; units.hold(.background, true) }
            return failures == 4 ? refuse(error) : ()
        }
        let since = fine ?? Date()
        fine = since
        guard gpu == .untried, -since.timeIntervalSinceNow >= (confirmed ? 0 : steady ? Self.short : Self.long) else { return }
        logI("bg", String(format: "iOS lets the GPU work in the background, %.1f s after the app left the screen", -left.timeIntervalSinceNow) + (failures > 0 ? " (\(failures) tries failed)" : ""))
        gpu = .allowed
        worked = true
        confirmed = failures == 0
        if !wavered { steady = true }
        units.hold(.background, false)
        draw()
    }

    /// Also from GPUFolding, if iOS has refused some of the unit's own work
    func refuse(_ why: String) {
        if gpu != .refused { logI("bg", "iOS does not let the GPU work in the background: \(why)") }
        gpu = .refused
        (worked, steady, confirmed) = (false, false, false)
        units.hold(.background, true)
    }

    // MARK: CPU

    /// iOS 27.3 ends an app in the background when a thread keeps one processor busy for more than half of three minutes, and
    /// has no documented way to ask for that. All threads of a core are about as busy as its CPU limit, which stays well below.
    /// Should iOS count the whole app, it ends it after a minute or two: from then on (`careful`) all threads together get
    /// less than one processor.
    static let safe = 35
    var cpuLimit: Int? {
        guard away, window == .open else { return nil }
        return careful ? max(5, 60 / max(1, engine.runThreads)) : Self.safe
    }

    private(set) var careful: Bool {
        get { UserDefaults.standard.bool(forKey: "backgroundCareful") }
        set { UserDefaults.standard.set(newValue, forKey: "backgroundCareful") }
    }

    /// Leaves a trace while a CPU unit folds in the background, which is still there if iOS ends the app.
    private func remember() {
        guard engine.cpuFolding else { return forget() }
        UserDefaults.standard.set([left.timeIntervalSince1970, Date().timeIntervalSince1970], forKey: "backgroundTrace")
    }
    private func forget() { UserDefaults.standard.removeObject(forKey: "backgroundTrace") }

    /// When the app starts
    func checkLastTime() {
        guard let t = UserDefaults.standard.array(forKey: "backgroundTrace") as? [Double], t.count == 2 else { return }
        forget()
        let lasted = t[1] - t[0]
        logW("bg", "the app was closed after \(formatDuration(lasted)) of folding in the background")
        if lasted < 300 && !careful {
            careful = true
            logW("bg", "that is what iOS does to an app that uses too much of the CPU: from now on slower in the background")
        }
    }
    /// The switch was turned on or off
    func reset() { careful = false; taskFailed = false }
}

extension Background: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        window = .opening
        draw()
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        window = .open
        logI("bg", "window open; CPU limit in the background \(cpuLimit.map { "\($0)%" } ?? "none")")
        decide(true)
        engine.applyCpuLimit()
        tryGPU()
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        window = .closed
        logW("bg", "window failed: \(error.localizedDescription)")
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ c: AVPictureInPictureController) {
        window = .closing
        guard away else { return }
        beginGrace()
        units.hold(.background, true)
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        window = .closed
        logI("bg", "window closed")
        // Closed by the user, unless the app is on its way back to the screen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if self.away && self.window == .closed && UIApplication.shared.applicationState == .background {
                self.forget()
                self.pause(false)
                self.engine.stopInBackground()
            }
            self.endGrace()
        }
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) { done(true) }
}

extension Background: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) { pause(!playing) }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange { CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { paused || !(on && (folding || engine.gettingWork)) }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize s: CMVideoDimensions) {}
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval i: CMTime, completion done: @escaping () -> Void) { done() }
}

/// Where the window opens from: iOS wants the picture to be on the app's screen. It lies behind everything else.
struct WindowSource: UIViewRepresentable {
    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            Background.shared.layer.frame = bounds
            CATransaction.commit()
        }
    }
    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.isUserInteractionEnabled = false
        v.layer.addSublayer(Background.shared.layer)
        return v
    }
    func updateUIView(_ v: Host, context: Context) {}
}
