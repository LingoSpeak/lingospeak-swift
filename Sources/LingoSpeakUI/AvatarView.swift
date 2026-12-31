import CoreVideo
import LingoSpeak
import QuartzCore
import SwiftUI

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// A SwiftUI view that shows an `AvatarEngine`'s frames.
///
/// ```swift
///     struct ContentView: View {
///             let engine: AvatarEngine
///
///             var body: some View {
///         // Square by default (512 by 512). An engine opened with frameMode upright
///         // returns the whole source frame instead (720 by 1280 for the served
///         // Maria); size such a view from the frames' width and height.
///         AvatarView(engine: engine, showsFrameRate: true)
///             .frame(width: 512, height: 512)
///     }
/// }
/// ```
///
/// The view draws each frame straight into a Core Animation layer: the layer's contents are set to
/// the frame's IOSurface-backed pixel buffer, with no copy, no image conversion and no SwiftUI
/// state that changes per frame, so SwiftUI does not re-render 25 times a second. The picture is
/// scaled to fit the view and keeps its aspect ratio.
///
/// The view subscribes to the engine's `AvatarEngine.frames()` when it appears and
/// cancels the subscription when it is removed. It shows pictures only: the sound of the frames is
/// played by a `VoiceAgent`, or by the app.
public struct AvatarView {
    /// The engine whose frames are shown.
    public let engine: AvatarEngine
    /// Whether a small overlay in the top-left corner shows the frames per second, updated once
    /// a second.
    public let showsFrameRate: Bool

    /// A view of `engine`'s frames.
    ///
    /// - Parameters:
    ///   - engine: The engine to show.
    ///   - showsFrameRate: Whether to show the frames-per-second overlay. Default `false`.
    public init(engine: AvatarEngine, showsFrameRate: Bool = false) {
        self.engine = engine
        self.showsFrameRate = showsFrameRate
    }

    /// Makes the object that reads the frames for the view.
    @MainActor
    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    /// Reads an engine's frames and hands them to the layer view, on the main actor.
    ///
    /// The frames are read by a task that the coordinator owns; the task is cancelled when the view
    /// is dismantled or shows another engine.
    @MainActor
    public final class Coordinator {
        private weak var view: AvatarLayerView?
        private var engine: AvatarEngine?
        private var frameTask: Task<Void, Never>?
        private var rateTask: Task<Void, Never>?
        private var framesSinceUpdate = 0
        private var lastUpdate = ContinuousClock.now

        /// A coordinator that shows nothing yet.
        public init() {}

        /// Shows `engine` in `view`, starting a new subscription when either changed.
        func attach(_ view: AvatarLayerView, engine: AvatarEngine, showsFrameRate: Bool) {
            view.showsFrameRate = showsFrameRate
            updateRateTask(showsFrameRate)
            if self.view === view, self.engine === engine, frameTask != nil {
                return
            }
            frameTask?.cancel()
            self.view = view
            self.engine = engine
            frameTask = Task { [weak self] in
                let frames = await engine.frames()
                for await frame in frames {
                    guard let self else { return }
                    self.show(frame)
                }
            }
        }

        /// Stops reading frames.
        func detach() {
            frameTask?.cancel()
            frameTask = nil
            rateTask?.cancel()
            rateTask = nil
            engine = nil
        }

        private func show(_ frame: AvatarFrame) {
            guard let view else { return }
            view.show(frame)
            framesSinceUpdate += 1
        }

        private func updateRateTask(_ showsFrameRate: Bool) {
            guard showsFrameRate else {
                rateTask?.cancel()
                rateTask = nil
                return
            }
            guard rateTask == nil else { return }
            framesSinceUpdate = 0
            lastUpdate = .now
            rateTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.updateRate()
                }
            }
        }

        private func updateRate() {
            let now = ContinuousClock.now
            let elapsed = now - lastUpdate
            let seconds =
                Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            guard seconds > 0 else { return }
            view?.setFrameRate(Double(framesSinceUpdate) / seconds)
            framesSinceUpdate = 0
            lastUpdate = now
        }
    }
}

#if os(macOS)
    extension AvatarView: NSViewRepresentable {
        /// Makes the layer-backed view that shows the frames.
        public func makeNSView(context: Context) -> NSView {
            let view = AvatarLayerView(frame: .zero)
            context.coordinator.attach(view, engine: engine, showsFrameRate: showsFrameRate)
            return view
        }

        /// Follows a change of engine or of the overlay setting.
        public func updateNSView(_ nsView: NSView, context: Context) {
            guard let view = nsView as? AvatarLayerView else { return }
            context.coordinator.attach(view, engine: engine, showsFrameRate: showsFrameRate)
        }

        /// Cancels the frame subscription when the view goes away.
        public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
            coordinator.detach()
        }
    }

    /// An `NSView` whose backing layer shows the frames.
    final class AvatarLayerView: NSView {
        private let frameRateLayer = CATextLayer()
        private var current: AvatarFrame?
        private var previous: AvatarFrame?

        var showsFrameRate = false {
            didSet { frameRateLayer.isHidden = !showsFrameRate }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            configure(layer: layer, frameRateLayer: frameRateLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("AvatarLayerView is made in code")
        }

        override func makeBackingLayer() -> CALayer {
            CALayer()
        }

        override var isOpaque: Bool { false }

        override func layout() {
            super.layout()
            placeFrameRateLayer(frameRateLayer, in: bounds, topIsMaxY: !isFlipped)
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            frameRateLayer.contentsScale = window?.backingScaleFactor ?? 2
        }

        func show(_ frame: AvatarFrame) {
            // The two newest frames are kept, so that their pixel buffers are not reused while
            // Core Animation may still be drawing them.
            previous = current
            current = frame
            setContents(of: layer, to: frame)
        }

        func setFrameRate(_ rate: Double) {
            setText(of: frameRateLayer, rate: rate)
        }
    }
#elseif os(iOS)
    extension AvatarView: UIViewRepresentable {
        /// Makes the view that shows the frames.
        public func makeUIView(context: Context) -> UIView {
            let view = AvatarLayerView(frame: .zero)
            context.coordinator.attach(view, engine: engine, showsFrameRate: showsFrameRate)
            return view
        }

        /// Follows a change of engine or of the overlay setting.
        public func updateUIView(_ uiView: UIView, context: Context) {
            guard let view = uiView as? AvatarLayerView else { return }
            context.coordinator.attach(view, engine: engine, showsFrameRate: showsFrameRate)
        }

        /// Cancels the frame subscription when the view goes away.
        public static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
            coordinator.detach()
        }
    }

    /// A `UIView` whose layer shows the frames.
    final class AvatarLayerView: UIView {
        private let frameRateLayer = CATextLayer()
        private var current: AvatarFrame?
        private var previous: AvatarFrame?

        var showsFrameRate = false {
            didSet { frameRateLayer.isHidden = !showsFrameRate }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            configure(layer: layer, frameRateLayer: frameRateLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("AvatarLayerView is made in code")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            placeFrameRateLayer(frameRateLayer, in: bounds, topIsMaxY: false)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            frameRateLayer.contentsScale = window?.screen.scale ?? 2
        }

        func show(_ frame: AvatarFrame) {
            previous = current
            current = frame
            setContents(of: layer, to: frame)
        }

        func setFrameRate(_ rate: Double) {
            setText(of: frameRateLayer, rate: rate)
        }
    }
#endif

/// Sets up the view's layer and the overlay.
@MainActor
private func configure(layer: CALayer?, frameRateLayer: CATextLayer) {
    guard let layer else { return }
    layer.contentsGravity = .resizeAspect
    layer.masksToBounds = true
    layer.actions = ["contents": NSNull()]
    frameRateLayer.isHidden = true
    frameRateLayer.fontSize = 12
    frameRateLayer.font = CTFontCreateUIFontForLanguage(.userFixedPitch, 12, nil)
    frameRateLayer.foregroundColor = CGColor(gray: 1, alpha: 1)
    frameRateLayer.backgroundColor = CGColor(gray: 0, alpha: 0.55)
    frameRateLayer.cornerRadius = 4
    frameRateLayer.alignmentMode = .center
    frameRateLayer.contentsScale = 2
    frameRateLayer.actions = ["contents": NSNull(), "string": NSNull(), "position": NSNull(),
                              "bounds": NSNull(), "hidden": NSNull()]
    frameRateLayer.string = "-- fps"
    layer.addSublayer(frameRateLayer)
}

/// Puts the overlay in the top-left corner.
@MainActor
private func placeFrameRateLayer(_ frameRateLayer: CATextLayer, in bounds: CGRect, topIsMaxY: Bool) {
    let size = CGSize(width: 64, height: 18)
    let inset: CGFloat = 8
    let y = topIsMaxY ? bounds.maxY - inset - size.height : bounds.minY + inset
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    frameRateLayer.frame = CGRect(origin: CGPoint(x: bounds.minX + inset, y: y), size: size)
    CATransaction.commit()
}

/// Shows a frame: the layer's contents become the frame's IOSurface. A frame without a
/// picture (dropped for a reader that fell behind) leaves the last picture held.
@MainActor
private func setContents(of layer: CALayer?, to frame: AvatarFrame) {
    guard let layer, let picture = frame.pixelBuffer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let surface = CVPixelBufferGetIOSurface(picture)?.takeUnretainedValue() {
        layer.contents = surface
    } else {
        layer.contents = frame.image
    }
    CATransaction.commit()
}

/// Writes the frame rate into the overlay.
@MainActor
private func setText(of frameRateLayer: CATextLayer, rate: Double) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    frameRateLayer.string = "\(Int(rate.rounded())) fps"
    CATransaction.commit()
}
