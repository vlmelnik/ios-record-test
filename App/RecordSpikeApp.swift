import SwiftUI

@main
struct RecordSpikeApp: App {
    @StateObject private var recorder = Recorder()

    var body: some Scene {
        WindowGroup {
            ContentView(recorder: recorder)
                // rectest://start, for a Shortcut or the Action button.
                .onOpenURL { if $0.host() == "start" { recorder.start() } }
                // For the simulator check.
                .task { if ProcessInfo.processInfo.arguments.contains("-start") { recorder.start() } }
        }
    }
}

struct ContentView: View {
    @ObservedObject var recorder: Recorder

    var body: some View {
        let screen = recorder.screen
        VStack(spacing: 16) {
            Text(screen.active ? (screen.running ? "Recording" : "Interrupted") : "Ready").font(.title.bold())
            Text("Elapsed \(clock(screen.elapsed))").monospacedDigit()
            Text("Recorded \(clock(screen.recorded))").monospacedDigit()
            Text("Missing \(Int(max(0, screen.elapsed - screen.recorded))) s, restarts \(screen.restarts)").monospacedDigit()
            if let previous = screen.previous { Text(previous).foregroundStyle(.orange).multilineTextAlignment(.center) }
            Button(screen.active ? "Stop" : "Start") { screen.active ? recorder.stop() : recorder.start() }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(screen.active ? .red : .blue)
            if !screen.active, !screen.files.isEmpty { ShareLink("Share result", items: screen.files) }
            ScrollView {
                Text(screen.tail.joined(separator: "\n")).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
