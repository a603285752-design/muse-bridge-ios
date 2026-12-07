import SwiftUI
import UIKit

@main
struct MuseBridgeApp: App {
    @StateObject private var coordinator = BridgeCoordinator()

    init() {
        // Pairing is a foreground ceremony: keep the screen awake while the
        // bridge is open so iOS does not throttle the advertisement.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .onAppear { coordinator.start() }
        }
    }
}
