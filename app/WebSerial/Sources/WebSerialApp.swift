import SwiftUI

@main
struct WebSerialApp: App {
    init() {
        SpikeXPCListener.shared.start() // M0 SPIKE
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
