import SwiftUI

@main
struct CarMixApp: App {
    @StateObject private var engine = ProbeModel()
    @StateObject private var store = OutputStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(engine)
                .environmentObject(store)
                .onAppear { engine.prepare() }
        }
    }
}
