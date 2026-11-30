import SwiftUI

struct ContentView: View {
    private let gestures: [(String, String)] = [
        ("4 finger swipe up", "Volume up"),
        ("4 finger swipe down", "Volume down"),
        ("4 finger tap", "Play / Pause"),
        ("3 finger tap", "Middle click at cursor")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("MacGestures")
                .font(.headline)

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

            HStack {
                Spacer()
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .help("Quit MacGestures")
            }
        }
        .padding(12)
        .frame(width: 280)
    }
}
