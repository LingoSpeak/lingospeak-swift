import LingoSpeak
import SwiftUI

/// Picks the avatar: Maria from the local package, or one of the organization's avatars,
/// downloaded with the API key.
struct AvatarPickerView: View {
    @Environment(DemoModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Choose an avatar")
                        .font(.largeTitle.weight(.semibold))
                    Text("The avatar runs on this Mac. Talk to it with the microphone once it is open.")
                        .foregroundStyle(.secondary)
                }
                localSection
                librarySection
            }
            .padding(32)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On this Mac")
                .font(.headline)
            HStack(spacing: 16) {
                Image(systemName: "person.crop.square")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                    .frame(width: 48)
                VStack(alignment: .leading, spacing: 3) {
                    if let avatar = model.localAvatar {
                        Text(avatar.name)
                            .font(.title3.weight(.medium))
                        Text("\(avatar.width) × \(avatar.height), \(avatar.fps) fps, local package")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if let problem = model.localAvatarProblem {
                        Text("Maria")
                            .font(.title3.weight(.medium))
                        Text(problem)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .lineLimit(3)
                    } else {
                        Text("Maria")
                            .font(.title3.weight(.medium))
                        Text("Reading the package")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Open") {
                    Task { await model.openLocalAvatar() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.localAvatar == nil)
            }
            .padding(16)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Your organization's library")
                    .font(.headline)
                Spacer()
                if model.isLoadingLibrary {
                    ProgressView()
                        .controlSize(.small)
                }
                Button(model.library.isEmpty ? "Load" : "Reload") {
                    Task { await model.loadLibrary() }
                }
                .disabled(model.isLoadingLibrary)
            }
            if let problem = model.libraryProblem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.library) { item in
                LibraryRow(item: item) {
                    Task { await model.download(item.id) }
                }
            }
        }
    }
}

/// One avatar of the library, with its download.
private struct LibraryRow: View {
    let item: DemoModel.LibraryItem
    let download: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.summary.name)
                    .font(.body.weight(.medium))
                Text(details)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let progress = item.progress {
                if progress >= 0 {
                    ProgressView(value: progress)
                        .frame(width: 140)
                    Text("\(Int(progress * 100))%")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            } else {
                Button(item.localURL == nil ? "Download" : "Open", action: download)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private var details: String {
        var parts = [item.summary.id]
        if let size = item.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: ", ")
    }
}
