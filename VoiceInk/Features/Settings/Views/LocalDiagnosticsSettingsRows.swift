import SwiftUI

struct LocalDiagnosticsSettingsRows: View {
    @ObservedObject var diagnostics: DictateLocalDiagnostics

    var body: some View {
        Toggle("Keep diagnostic events on this Mac", isOn: Binding(
            get: { diagnostics.enabled }, set: { diagnostics.setEnabled($0) }
        ))
        .disabled(diagnostics.failure == .unavailable)
        .onAppear { diagnostics.refreshEvidence() }

        if let failure = diagnostics.failure {
            LabeledContent {
                Button("Retry") { diagnostics.retry() }
            } label: {
                switch failure {
                case .unavailable: Text("Local diagnostics unavailable")
                case .enable: Text("Couldn’t enable local diagnostics")
                case .erase: Text("Couldn’t finish turning off local diagnostics")
                case .write: Text("Couldn’t save a diagnostic event")
                case .read: Text("Couldn’t read local diagnostics")
                }
            }
        }

        if diagnostics.enabled {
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
