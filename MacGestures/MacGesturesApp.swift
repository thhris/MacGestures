import SwiftUI

@main
struct MacGesturesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("MacGestures", systemImage: "hand.raised.fingers.spread") {
            ContentView()
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        GestureController.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        GestureController.shared.stop()
    }
}
