import SwiftUI
import ServiceManagement

struct ContentView: View {
    @State private var launchAtLoginEnabled = false
    @State private var loginItemError: String?

    private let gestures: [(String, String)] = [
        ("4 finger swipe up", "Volume up"),
        ("4 finger swipe down", "Volume down"),
        ("4 finger tap", "Play / Pause"),
        ("3 finger tap", "Middle click at cursor")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MacGestures")
                    .font(.headline)
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .help("Quit MacGestures")
            }

            Divider()

            ForEach(gestures, id: \.0) { gesture in
                HStack(spacing: 12) {
                    Text(gesture.0)
                    Spacer(minLength: 8)
                    Text(gesture.1)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Toggle("Start at login", isOn: $launchAtLoginEnabled)
                .onChange(of: launchAtLoginEnabled) { _, enabled in
                    guard enabled != isLoginItemEnabled else { return }
                    do {
                        if enabled {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                        launchAtLoginEnabled = isLoginItemEnabled
                    } catch {
                        launchAtLoginEnabled = isLoginItemEnabled
                        loginItemError = error.localizedDescription
                    }
                }
        }
        .padding(12)
        .frame(width: 280)
        .onAppear {
            refreshStatus()
        }
        .alert("Unable to Update Login Item", isPresented: Binding(
            get: { loginItemError != nil },
            set: { if !$0 { loginItemError = nil } }
        )) {
            Button("OK") {
                loginItemError = nil
            }
        } message: {
            Text(loginItemError ?? "")
        }
    }

    private var isLoginItemEnabled: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    private func refreshStatus() {
        launchAtLoginEnabled = isLoginItemEnabled
    }
}
