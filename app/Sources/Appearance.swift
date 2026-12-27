import SwiftUI

/// Light or dark, for the app and the picture in the small window. The dimmed screen has its own colors.
enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    static let key = "appearance"
    var style: UIUserInterfaceStyle { self == .system ? .unspecified : self == .light ? .light : .dark }

    /// What the choice comes to at the moment, for what isn't drawn by a window of the app. iOS tells an app in the background
    /// only when it comes back that the device has changed from light to dark, so the small window follows then too.
    static var isLight: Bool {
        let chosen = UserDefaults.standard.string(forKey: key).flatMap(Appearance.init) ?? .system
        guard chosen == .system else { return chosen == .light }
        return UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.userInterfaceStyle == .light }
    }
}

extension UIColor {
    static func themed(light: UIColor, dark: UIColor) -> UIColor { UIColor { $0.userInterfaceStyle == .light ? light : dark } }
}

/// Gives the window that it is in the chosen style: also sheets, dialogs and bars follow that.
struct WindowStyle: UIViewRepresentable {
    let style: UIUserInterfaceStyle

    final class Host: UIView {
        var style = UIUserInterfaceStyle.unspecified { didSet { window?.overrideUserInterfaceStyle = style } }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.overrideUserInterfaceStyle = style
        }
    }
    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: Host, context: Context) { v.style = style }
}
