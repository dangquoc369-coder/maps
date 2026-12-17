import CoreLocation
import MapKit
import UserNotifications

struct Turn {
    let location: CLLocation
    let text: String
}

// Phản hồi của OSRM
private struct OSRM: Decodable {
    struct Route: Decodable { let geometry: Geometry; let legs: [Leg] }
    struct Geometry: Decodable { let coordinates: [[Double]] }
    struct Leg: Decodable { let steps: [Step] }
    struct Step: Decodable { let name: String; let maneuver: Maneuver }
    struct Maneuver: Decodable { let type: String; let modifier: String?; let location: [Double] }
    let routes: [Route]
}

@MainActor
final class Navigator: NSObject, ObservableObject, CLLocationManagerDelegate, UNUserNotificationCenterDelegate {
    @Published var status = "Nhập điểm đến"
    @Published var route: [CLLocationCoordinate2D] = []
    @Published var running = false

    private let gps = CLLocationManager()
    private var destination: CLLocationCoordinate2D?
    private var turns: [Turn] = []
    private var index = 0
    private var warnedFar = false
    private var warnedNear = false
    private var closest = Double.infinity
    private var lastRoute = Date.distantPast
    private var loading = false

    override init() {
        super.init()
        gps.delegate = self
        gps.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        gps.activityType = .automotiveNavigation
        gps.pausesLocationUpdatesAutomatically = false
        UNUserNotificationCenter.current().delegate = self
    }

    func prepare() {
        gps.requestWhenInUseAuthorization()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func start(_ query: String) async {
        guard let here = gps.location else {
            status = "Chưa có GPS, thử lại sau vài giây"
            gps.requestLocation()
            return
        }
        let search = MKLocalSearch.Request()
        search.naturalLanguageQuery = query
        search.region = MKCoordinateRegion(center: here.coordinate, latitudinalMeters: 30000, longitudinalMeters: 30000)
        guard let item = try? await MKLocalSearch(request: search).start().mapItems.first else {
            status = "Không tìm thấy địa điểm"
            return
        }
        destination = item.placemark.coordinate
        guard await loadRoute(from: here) else { return }
        running = true
        gps.allowsBackgroundLocationUpdates = true
        gps.showsBackgroundLocationIndicator = true
        gps.startUpdatingLocation()
        send("Bat dau: " + plain(item.name ?? query))
    }

    func stop() {
        running = false
        gps.stopUpdatingLocation()
        gps.allowsBackgroundLocationUpdates = false
        route = []
        status = "Đã dừng"
    }

    // Thử band: khoá iPhone ngay sau khi bấm
    func test() { send("RE PHAI 150m - Thu band", delay: 8) }

    private func loadRoute(from: CLLocation) async -> Bool {
        guard let to = destination, !loading else { return false }
        loading = true
        defer { loading = false }
        lastRoute = Date()
        let a = from.coordinate
        let link = "https://router.project-osrm.org/route/v1/driving/\(a.longitude),\(a.latitude);\(to.longitude),\(to.latitude)?steps=true&overview=full&geometries=geojson"
        guard let url = URL(string: link),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let found = try? JSONDecoder().decode(OSRM.self, from: data).routes.first else {
            status = "Không lấy được lộ trình, kiểm tra mạng"
            return false
        }
        route = found.geometry.coordinates.map { CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0]) }
        turns = found.legs.flatMap(\.steps).dropFirst().map { step in
            Turn(location: CLLocation(latitude: step.maneuver.location[1], longitude: step.maneuver.location[0]),
                 text: label(step.maneuver.type, step.maneuver.modifier) + (step.name.isEmpty ? "" : " - " + plain(step.name)))
        }
        index = 0
        resetWarnings()
        return true
    }

    private func label(_ type: String, _ modifier: String?) -> String {
        if type == "arrive" { return "DEN NOI" }
        if type.contains("roundabout") || type == "rotary" { return "VONG XUYEN" }
        switch modifier ?? "" {
        case "left", "sharp left": return "RE TRAI"
        case "right", "sharp right": return "RE PHAI"
        case "slight left": return "CHECH TRAI"
        case "slight right": return "CHECH PHAI"
        case "uturn": return "QUAY DAU"
        default: return "DI THANG"
        }
    }

    // Band có thể không hiện được dấu tiếng Việt
    private func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "đ", with: "d").replacingOccurrences(of: "Đ", with: "D")
            .folding(options: .diacriticInsensitive, locale: nil)
    }

    private func resetWarnings() {
        warnedFar = false
        warnedNear = false
        closest = .infinity
    }

    private func update(_ here: CLLocation) {
        guard running, here.horizontalAccuracy >= 0, here.horizontalAccuracy < 50, index < turns.count else { return }
        if offRoute(here) > 60, Date().timeIntervalSince(lastRoute) > 15 {
            Task { if await loadRoute(from: here) { send("Da doi lo trinh") } }
            return
        }
        let turn = turns[index]
        let d = here.distance(from: turn.location)
        closest = min(closest, d)
        status = "\(turn.text) • \(Int(d)) m"
        if d < 50, !warnedNear {
            warnedNear = true
            warnedFar = true
            send("\(turn.text) NGAY")
        } else if d < 220, !warnedFar {
            warnedFar = true
            send("\(Int(d / 10) * 10)m \(turn.text)")
        }
        // Đã qua ngã rẽ
        if closest < 40, d < 20 || d > closest + 15 {
            index += 1
            resetWarnings()
            if index == turns.count { stop() }
        }
    }

    // Khoảng cách (m) từ vị trí đến đường đi
    private func offRoute(_ here: CLLocation) -> Double {
        let p = MKMapPoint(here.coordinate)
        let pts = route.map { MKMapPoint($0) }
        var best = Double.infinity
        for (a, b) in zip(pts, pts.dropFirst()) {
            let dx = b.x - a.x, dy = b.y - a.y
            let len = dx * dx + dy * dy
            let t = len == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len))
            best = min(best, p.distance(to: MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)))
        }
        return best
    }

    private func send(_ text: String, delay: TimeInterval = 0) {
        let content = UNMutableNotificationContent()
        content.title = text
        content.sound = .default
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        Task { @MainActor in self.update(last) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
