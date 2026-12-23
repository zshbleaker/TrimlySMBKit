import SwiftUI

/// Runs the measurements of `smbprobe bench` on a television or a phone, see
/// the README beside the project.
@main
struct ProbeApp: App {
    @State private var model = ProbeModel(environment: ProcessInfo.processInfo.environment)

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}
