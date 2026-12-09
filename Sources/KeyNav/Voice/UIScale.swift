import AppKit

/// How big the dictation bar and review window are drawn, per screen.
///
/// The built-in screen is read from about 2 feet away; an external monitor from about 5 feet.
/// Text should look the same size to the eye in both places, so the scale grows with the viewing
/// distance and with how small a point is on that screen (points per inch, from the display's
/// physical size). ⌘= / ⌘− in the review window adjust it; the choice is kept per kind of screen.
@MainActor
enum UIScale {
    enum Kind: String { case builtIn, external }

    /// Inches from the eye.
    private static let builtInDistance: CGFloat = 24
    private static let externalDistance: CGFloat = 60
    /// Points per inch of a MacBook screen at its default resolution (the size the UI was designed at).
    private static let referencePPI: CGFloat = 127
    /// The design size, very slightly enlarged, for the built-in screen.
    private static let builtInScale: CGFloat = 1.15

    static func kind(of screen: NSScreen?) -> Kind {
        guard let id = displayID(screen) else { return .builtIn }
        return CGDisplayIsBuiltin(id) != 0 ? .builtIn : .external
    }

    static func automatic(for screen: NSScreen?) -> CGFloat {
        guard kind(of: screen) == .external else { return builtInScale }
        var ppi = referencePPI * 0.87   // a typical 34" monitor, if the size can't be read
        if let screen, let id = displayID(screen) {
            let mm = CGDisplayScreenSize(id).width
            if mm > 100 { ppi = screen.frame.width / (mm / 25.4) }
        }
        let s = builtInScale * (externalDistance / builtInDistance) * (ppi / referencePPI)
        return min(max(s, 1.6), 3.2)
    }

    /// The scale to draw at on `screen`: your adjustment for that kind of screen, or the automatic one.
    static func scale(for screen: NSScreen?) -> CGFloat {
        let saved = UserDefaults.standard.double(forKey: key(kind(of: screen)))
        return saved > 0 ? CGFloat(saved) : automatic(for: screen)
    }

    /// Makes things bigger (`steps` > 0) or smaller on this kind of screen; returns the new scale.
    @discardableResult
    static func adjust(_ steps: Int, on screen: NSScreen?) -> CGFloat {
        let s = min(max(scale(for: screen) * pow(1.1, CGFloat(steps)), 0.8), 4)
        UserDefaults.standard.set(Double(s), forKey: key(kind(of: screen)))
        log.notice("ui scale for \(kind(of: screen).rawValue, privacy: .public) screen: \(String(format: "%.2f", s), privacy: .public)")
        return s
    }

    /// Back to the automatic size on this kind of screen.
    static func reset(on screen: NSScreen?) {
        UserDefaults.standard.removeObject(forKey: key(kind(of: screen)))
    }

    static var mouseScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    }

    private static func key(_ kind: Kind) -> String { "uiScale.\(kind.rawValue)" }

    private static func displayID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
