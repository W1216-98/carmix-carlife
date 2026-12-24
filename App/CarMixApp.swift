import SwiftUI

@main
struct CarMixApp: App {
    @StateObject private var engine = ProbeModel()
    @StateObject private var store = OutputStore()
    @StateObject private var display = DisplayStore()
    @StateObject private var vehicles = VehicleStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(engine)
                .environmentObject(store)
                .environmentObject(display)
                .environmentObject(vehicles)
                .onAppear { engine.prepare() }
                .onOpenURL { url in
                    guard let command = CarLifeProjectionURL.parse(url) else { return }
                    engine.handleProjectionRequest(command, source: "url")
                }
        }
    }
}
