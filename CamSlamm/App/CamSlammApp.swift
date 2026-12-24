import SwiftUI

@main
struct CamSlammApp: App {
    var body: some SwiftUI.Scene {
        WindowGroup("CamSlamm") {
            ContentView()
        }
        .commands {
            CommandGroup(replacing: .saveItem) {
                // Intentionally replaced so Cmd+S can trigger Screen Share mode in Module 5.
            }
        }
    }
}

private struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.badge.waveform")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("CamSlamm")
                .font(.title2.bold())
            Text("Module 0 Scaffold — Ready for Capture & Compositor Modules")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 640, minHeight: 400)
        .padding()
    }
}
