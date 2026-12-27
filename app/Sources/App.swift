import SwiftUI
import BackgroundTasks

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        signal(SIGPIPE, SIG_IGN)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Engine.bgTaskID, using: nil) { task in
            guard let t = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Engine.shared.handleBackgroundTask(t)
        }
        Engine.shared.bootstrap()
        return true
    }
}

@main
struct FoldingApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var engine = Engine.shared
    @StateObject private var log = Log.shared

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(engine).environmentObject(log)
        }
        .onChange(of: phase) { _, p in
            switch p {
            case .background: logI("app", "entered background"); Dimmer.shared.wake(); engine.didEnterBackground(); Log.shared.flush()
            case .active: logI("app", "active"); engine.willEnterForeground()
            case .inactive: break
            @unknown default: break
            }
        }
    }
}
