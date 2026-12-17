import SwiftUI
import MapKit

@main
struct DQNavigationApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct ContentView: View {
    @StateObject private var nav = Navigator()
    @State private var query = ""
    @State private var camera: MapCameraPosition = .userLocation(followsHeading: true, fallback: .automatic)

    var body: some View {
        Map(position: $camera) {
            UserAnnotation()
            if !nav.route.isEmpty {
                MapPolyline(coordinates: nav.route).stroke(.blue, lineWidth: 6)
            }
        }
        .mapControls { MapUserLocationButton() }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Text(nav.status).font(.title3.bold())
                TextField("Điểm đến", text: $query).textFieldStyle(.roundedBorder)
                HStack {
                    Button(nav.running ? "Dừng" : "Bắt đầu") {
                        if nav.running { nav.stop() }
                        else {
                            camera = .userLocation(followsHeading: true, fallback: .automatic)
                            Task { await nav.start(query) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Thử band") { nav.test() }.buttonStyle(.bordered)
                }
            }
            .padding()
            .background(.regularMaterial)
        }
        .onAppear { nav.prepare() }
    }
}
