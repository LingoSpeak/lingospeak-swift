import LingoSpeak
import SwiftUI

/// The engine's numbers over the avatar: frames per second, the frame time's median and 95th
/// percentile, skipped frames, and the latency of each stage of the last turn.
struct PerformanceOverlay: View {
    let figures: PerformanceFigures
    let timeline: TurnTimeline?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            row("fps", figures.framesPerSecond.map { String(format: "%.1f", $0) })
            row("frame p50", milliseconds(figures.frameTimeP50))
            row("frame p95", milliseconds(figures.frameTimeP95))
            row("skipped", figures.framesSkipped.map(String.init))
            if let timeline {
                Rectangle()
                    .fill(.white.opacity(0.25))
                    .frame(height: 1)
                    .padding(.vertical, 3)
                Text("turn \(timeline.turn) latency")
                    .foregroundStyle(.white.opacity(0.6))
                ForEach(LatencyStage.stages(of: timeline)) { stage in
                    row(stage.name, milliseconds(stage.milliseconds))
                }
            } else if !figures.engineReady {
                Text("models loading")
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(10)
        .frame(width: 196)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Performance")
    }

    private func row(_ name: String, _ value: String?) -> some View {
        HStack {
            Text(name)
                .foregroundStyle(.white.opacity(0.75))
            Spacer(minLength: 8)
            Text(value ?? "-")
                .monospacedDigit()
        }
    }

    private func milliseconds(_ value: Double?) -> String? {
        value.map { String(format: "%.0f ms", $0) }
    }
}
