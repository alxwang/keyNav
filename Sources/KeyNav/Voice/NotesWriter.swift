import AppKit
import CoreLocation

/// Creates Apple Notes notes through AppleScript. The first line of a note is its title.
@MainActor
enum NotesWriter {
    enum Failure: LocalizedError {
        case notAllowed, script(String)

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                "KeyNav isn't allowed to control Notes: System Settings → Privacy & Security → Automation → KeyNav → Notes."
            case .script(let m): "Couldn't save to Notes: \(m)"
            }
        }
    }

    /// "2026-12-08 15:42 · Xuhui, Shanghai" (or just the time without a place).
    static func title(date: Date = Date(), place: String?) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let stamp = f.string(from: date)
        guard let place, !place.isEmpty else { return stamp }
        return "\(stamp) · \(place)"
    }

    /// The note body as the HTML Notes stores: a heading line, then one <div> per line.
    static func html(title: String, body: String) -> String {
        let lines = body.components(separatedBy: .newlines).map { line in
            line.isEmpty ? "<div><br></div>" : "<div>\(escapeHTML(line))</div>"
        }
        return "<div><h1>\(escapeHTML(title))</h1></div>" + lines.joined()
    }

    static func save(title: String, body: String) throws {
        let source = """
        tell application "Notes"
            make new note with properties {body:"\(escapeAppleScript(html(title: title, body: body)))"}
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { throw Failure.script("bad script") }
        script.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 || code == -10004 { throw Failure.notAllowed }
            throw Failure.script(error[NSAppleScript.errorMessage] as? String ?? "error \(code)")
        }
    }

    static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func escapeAppleScript(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// The current place as a short name ("Xuhui, Shanghai"), for note titles. Looked up when the
/// review window opens, so it's usually ready by the time Notes is chosen; cached for 10 minutes.
@MainActor
final class PlaceLookup: NSObject, CLLocationManagerDelegate {
    static let shared = PlaceLookup()

    private let manager = CLLocationManager()
    private(set) var placeName: String?
    private var updatedAt: Date?
    private var looking = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func refresh() {
        if let updatedAt, Date().timeIntervalSince(updatedAt) < 600, placeName != nil { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways:
            guard !looking else { return }
            looking = true
            manager.requestLocation()
        default:
            break   // denied: titles carry only the time
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            let status = self.manager.authorizationStatus
            if status == .authorized || status == .authorizedAlways { self.refresh() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor in self.name(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.looking = false
            log.notice("location unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func name(_ location: CLLocation) {
        CLGeocoder().reverseGeocodeLocation(location) { placemarks, _ in
            let p = placemarks?.first
            // Most specific first: district, city (e.g. "徐汇区, 上海市" or "Mission District, San Francisco").
            let parts = [p?.subLocality, p?.locality ?? p?.administrativeArea].compactMap { $0 }
            var seen = Set<String>()
            let name = parts.filter { seen.insert($0).inserted }.joined(separator: ", ")
            Task { @MainActor in
                self.looking = false
                if !name.isEmpty {
                    self.placeName = name
                    self.updatedAt = Date()
                }
            }
        }
    }
}
