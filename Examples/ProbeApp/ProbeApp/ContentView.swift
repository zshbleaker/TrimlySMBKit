import SwiftUI

struct ContentView: View {
    @Bindable var model: ProbeModel

    var body: some View {
        content
            .task { model.startIfAsked() }
    }

    #if os(tvOS)
    /// The form beside the results, each scrolled with the remote on its own.
    private var content: some View {
        HStack(alignment: .top, spacing: 60) {
            Form { fields }
                .frame(width: 700)
                .focusSection()
            List { outcome }
                .focusSection()
        }
    }
    #else
    private var content: some View {
        NavigationStack {
            Form {
                fields
                outcome
            }
            .navigationTitle("SMB Probe")
        }
    }
    #endif

    @ViewBuilder private var fields: some View {
        Section("Server") {
            field("Host", $model.host)
            field("Port", $model.port)
            field("User, empty for guest", $model.user)
            SecureField("Password", text: $model.password)
            field("Domain", $model.domain)
            Toggle("Require encryption", isOn: $model.requiresEncryption)
        }
        Section("Measurement") {
            field("File, as share/folder/name", $model.path)
            field("Scenarios, empty for all", $model.scenarios)
            field("Seconds", $model.seconds)
            field("Playback, Mbit/s", $model.megabitsPerSecond)
        }
        Section {
            Button(model.isRunning ? "Stop" : "Run") {
                model.isRunning ? model.stop() : model.run()
            }
        }
    }

    private func field(_ title: LocalizedStringKey, _ text: Binding<String>) -> some View {
        TextField(title, text: text)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }

    @ViewBuilder private var outcome: some View {
        if !model.status.isEmpty {
            Section {
                HStack {
                    Text(model.status)
                    if model.isRunning {
                        Spacer()
                        ProgressView()
                    }
                }
            }
        }
        ForEach(model.results, id: \.scenario) { result in
            Section(result.scenario.rawValue) {
                ForEach(result.metrics, id: \.name) { metric in
                    row {
                        LabeledContent(metric.name) {
                            Text("\(ProbeTable.number(metric.value, metric.unit)) \(metric.unit.rawValue)")
                                .monospacedDigit()
                        }
                    }
                }
                if let note = result.note {
                    row { Text(note) }
                }
                if let failure = result.failure {
                    row { Text(failure).foregroundStyle(.red) }
                }
            }
        }
    }

    /// A television scrolls to what has the focus, so every row can take it.
    private func row(@ViewBuilder _ content: () -> some View) -> some View {
        #if os(tvOS)
        content().focusable()
        #else
        content()
        #endif
    }
}
