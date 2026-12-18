import SwiftUI

struct LocalDiagnosticsSettingsRows: View {
    @ObservedObject var diagnostics: DictateLocalDiagnostics

    var body: some View {
        Toggle("Keep diagnostic events on this Mac", isOn: Binding(
            get: { diagnostics.enabled }, set: { diagnostics.setEnabled($0) }
        ))
        .disabled(diagnostics.managed == false || (diagnostics.managed == true && !diagnostics.enabled) || diagnostics.failure == .unavailable)
        .onAppear { diagnostics.refreshEvidence() }

        if diagnostics.managed == true {
            Text(diagnostics.enabled ? "Your organization started this observation. Turn it off to stop and erase diagnostic events." : "This managed observation is off.")
                .font(.caption)
        } else if diagnostics.managed == false {
            Text("Managed by your organization")
                .font(.caption)
        }

        if let failure = diagnostics.failure {
            LabeledContent {
                HStack {
                    if failure == .resume && diagnostics.managed != false {
                        Button("Turn off and erase") { diagnostics.setEnabled(false) }
                    }
                    Button("Retry") { diagnostics.retry() }
                }
            } label: {
                switch failure {
                case .unavailable: Text("Local diagnostics unavailable")
                case .resume: Text("Couldn’t open local diagnostics")
                case .enable: Text("Couldn’t enable local diagnostics")
                case .erase: Text("Couldn’t finish turning off local diagnostics")
                case .write: Text("Couldn’t save a diagnostic event")
                case .read: Text("Couldn’t read local diagnostics")
                }
            }
        }

        if diagnostics.enabled && diagnostics.failure == nil {
            LabeledContent("Observing since") { Text(diagnostics.observationStart.formatted(.iso8601)) }
            LabeledContent("Latest silent input") {
                if let event = diagnostics.latestSilentInput {
                    Text(event.formatted(.iso8601))
                } else {
                    Text("None observed")
                }
            }
        }
    }
}
