import SwiftUI

@main
struct WebSerialApp: App {
    init() {
        BridgeListener.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("WebSerial for Safari")
                .font(.title2)
            Text("Pre-alpha scaffold. Enable the extension in Safari → Settings → Extensions.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(minWidth: 420)
    }
}
