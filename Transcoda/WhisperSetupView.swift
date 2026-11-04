import SwiftUI

// Progress sheet for WhisperSetup — shown while the transcription environment
// is being built, then the outcome. Presented by ContentView.
struct WhisperSetupView: View {
    @ObservedObject var setup: WhisperSetup

    private var isRunning: Bool { setup.state == .running }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .foregroundStyle(.secondary)
                Text("Set Up Transcription")
                    .font(.headline)
            }

            statusRow

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(setup.logLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .id(index)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .frame(height: 170)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
                .onChange(of: setup.logLines.count) {
                    if let last = setup.logLines.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }

            HStack {
                Spacer()
                switch setup.state {
                case .running:
                    Button("Cancel") { setup.cancel() }
                case .succeeded:
                    Button("Done") { setup.dismissProgress() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                case .failed:
                    Button("Close") { setup.dismissProgress() }
                    Button("Try Again") { setup.beginSetup() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                case .idle:
                    Button("Close") { setup.dismissProgress() }
                }
            }
        }
        .padding(20)
        .frame(width: 540)
        // Escape / click-away mustn't hide a setup that's still running.
        .interactiveDismissDisabled(isRunning)
    }

    @ViewBuilder
    private var statusRow: some View {
        switch setup.state {
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView().progressViewStyle(.linear)
                Text("Installing the transcription tools. This can take a few minutes and needs an internet connection — keep Transcoda open.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .succeeded:
            VStack(alignment: .leading, spacing: 6) {
                Label("Transcription is ready to use.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("The first time you transcribe a file, it will download the Whisper speech-recognition model (several hundred MB) from the internet. That only happens once — after that it's cached on this Mac and transcription needs no internet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .idle:
            EmptyView()
        }
    }
}
