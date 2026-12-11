import LingoSpeak
import LingoSpeakUI
import SwiftUI

/// The session: the avatar, the performance overlay, the live transcript and the microphone.
struct SessionView: View {
    @Environment(DemoModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            // The performance panel has its own column on the stage, so it never covers the face.
            HStack(alignment: .top, spacing: 0) {
                avatar
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                PerformanceOverlay(figures: model.performance, timeline: model.lastTimeline)
                    .padding(12)
            }
            .background(Color.black)
            .frame(maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)

            TranscriptView(lines: model.transcript, avatarName: model.avatarName)
                .frame(height: 190)
                .background(.background)

            Divider()
            controls
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let engine = model.engine {
            // The view draws the engine's frames itself, straight into its layer.
            AvatarView(engine: engine)
                .aspectRatio(
                    CGFloat(engine.package.width) / CGFloat(max(engine.package.height, 1)),
                    contentMode: .fit)
        } else {
            VStack(spacing: 12) {
                if case .failed = model.phase {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }
                Text(model.statusText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .foregroundStyle(.white)
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Button {
                Task { await model.closeSession() }
            } label: {
                Label("End session", systemImage: "xmark.circle")
            }
            .disabled(model.isScripted || model.phase == .closing || model.phase == .opening)

            Spacer()

            HStack(spacing: 8) {
                if model.phase == .startingAgent || model.phase == .opening {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(model.statusText)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if model.meteringOn {
                    Text("metered")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }

            Spacer()

            if model.isScripted {
                Label(model.options.inputWAV?.lastPathComponent ?? "file", systemImage: "waveform")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.quaternary, in: Capsule())
                    .help("Scripted run: the voice comes from a file, and the microphone is off")
            } else {
                MicrophoneButton(isListening: model.isListening, isBusy: model.phase == .startingAgent) {
                    Task { await model.toggleMicrophone() }
                }
                .disabled(model.engine == nil || model.phase == .startingAgent || model.phase == .closing)
            }
        }
    }
}

/// The round microphone button.
private struct MicrophoneButton: View {
    let isListening: Bool
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isListening ? "stop.fill" : "mic.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(isListening ? Color.red : Color.accentColor, in: Circle())
                .opacity(isBusy ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .help(isListening ? "Stop listening" : "Talk to the avatar")
        .accessibilityLabel(isListening ? "Stop listening" : "Start listening")
    }
}

/// The conversation so far.
struct TranscriptView: View {
    let lines: [DemoModel.TranscriptLine]
    let avatarName: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if lines.isEmpty {
                        Text("The conversation appears here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(line.speaker == .user ? "You" : avatarName)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(line.speaker == .user ? Color.secondary : Color.accentColor)
                                .frame(width: 64, alignment: .leading)
                            Text(line.text)
                                .foregroundStyle(line.isFinal ? .primary : .secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(line.id)
                    }
                }
                .padding(16)
            }
            .onChange(of: lines.last?.text) {
                if let last = lines.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }
}
