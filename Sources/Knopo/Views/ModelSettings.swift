import SwiftUI

struct ModelSettings: View {
    @ObservedObject private var model = E5Download.shared

    var body: some View {
        Section("Search model") {
            LabeledContent("Multilingual E5 Small · INT8") {
                switch model.state {
                case .checking:
                    ProgressView().controlSize(.small)
                case .missing:
                    Button("Download (123 MB)") { model.start() }
                case .downloading(let fraction):
                    Text(fraction, format: .percent)
                        .monospacedDigit()
                    Button("Cancel") { model.cancel() }
                case .failed:
                    Button("Retry") { model.start() }
                case .installed:
                    Label("Downloaded", systemImage: "checkmark.circle")
                }
            }
            if case .downloading(let fraction) = model.state {
                ProgressView(value: fraction)
            } else if model.state == .failed {
                Text("Couldn’t download or verify the model. Check your connection and free disk space.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
