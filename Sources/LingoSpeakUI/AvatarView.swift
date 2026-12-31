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
///
/// Pass `onShow` to be told when each picture goes on screen: see
/// ``AvatarView/init(engine:showsFrameRate:onShow:)`` for exactly what is reported, and when.
public struct AvatarView {
    /// The engine whose frames are shown.
    public let engine: AvatarEngine
    /// Whether a small overlay in the top-left corner shows the frames per second, updated once
    /// a second.
    public let showsFrameRate: Bool
    /// Reports each picture shown, or `nil` when no report is wanted. See
    /// ``AvatarView/init(engine:showsFrameRate:onShow:)``.
    public let onShow: (@MainActor (AvatarFrame, TimeInterval) -> Void)?

    /// A view of `engine`'s frames.
    ///
    /// - Parameters:
    ///   - engine: The engine to show.
    ///   - showsFrameRate: Whether to show the frames-per-second overlay. Default `false`.
    ///   - onShow: Reports every picture the view shows. Default `nil`, and then the view takes
    ///     no host time and calls nothing for a frame.
    ///
    ///     The closure is called on the main actor, once for every frame the view shows,
    ///     immediately after that frame's picture has been assigned to the view's layer, in the
    ///     same main-actor turn and before the next frame is shown. Keep it brief: it runs
    ///     where the next picture is shown from, and do not keep the frame longer than you need
    ///     it. A frame's picture comes from a pool of reusable buffers: a frame you keep holds
    ///     its buffer out of reuse while you hold it, and the engine makes fresh buffers for
    ///     the frames after it instead, so keeping many frames costs a picture buffer (its
    ///     width by its height by 4 bytes) and an audio buffer for each one kept. A kept frame
    ///     itself stays exactly as it was. It receives:
    ///
    ///     - the frame shown, exactly as it arrived: its ``AvatarFrame/index``,
    ///       ``AvatarFrame/isRepeat``, ``AvatarFrame/isIdle``, ``AvatarFrame/isSpeech`` and
    ///       ``AvatarFrame/audio`` are those of the picture on the screen;
    ///     - the host time at which the picture goes on screen, in seconds: `CACurrentMediaTime()`
    ///       sampled on the main actor immediately before the picture is assigned to the layer.
    ///       This is the mach-based elapsed-time clock of the host: it does not follow the wall
    ///       clock, its starting point is arbitrary, and only differences between values taken
    ///       in the same process are meaningful. It is on the same seconds scale as
    ///       `AVAudioTime.seconds(forHostTime:)`, so a picture's host time can be compared with
    ///       the host time at which a frame's audio is played. The view cannot know when the
    ///       picture is actually presented on the screen, which a later display refresh decides,
    ///       so the reported moment is the assignment to the layer, as close to it as the view
    ///       can know.
    ///
    ///     A frame carrying a repeated picture is reported like any other frame, once, with its
    ///     own index and host time and ``AvatarFrame/isRepeat`` set, although the picture on
    ///     screen does not change. Idle frames are reported too. When the view value changes,
    ///     the closure from the newest value is the one called for the frames shown from then on.
    public init(
        engine: AvatarEngine, showsFrameRate: Bool = false,
        onShow: (@MainActor (AvatarFrame, TimeInterval) -> Void)? = nil
    ) {
        self.engine = engine
        self.showsFrameRate = showsFrameRate
        self.onShow = onShow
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
        private var onShow: (@MainActor (AvatarFrame, TimeInterval) -> Void)?
        private var frameTask: Task<Void, Never>?
        private var rateTask: Task<Void, Never>?
        private var framesSinceUpdate = 0
        private var lastUpdate = ContinuousClock.now

        /// A coordinator that shows nothing yet.
        public init() {}

        /// Shows `engine` in `view`, starting a new subscription when either changed.
        func attach(
            _ view: AvatarLayerView, engine: AvatarEngine, showsFrameRate: Bool,
            onShow: (@MainActor (AvatarFrame, TimeInterval) -> Void)?
        ) {
            view.showsFrameRate = showsFrameRate
            self.onShow = onShow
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
            onShow = nil
        }

        /// Shows a frame in the view. Internal, so tests can show a frame without a running
        /// subscription.
        func show(_ frame: AvatarFrame) {
            guard let view else { return }
            if let onShow {
                // Taken immediately before the picture is assigned to the layer, and reported
                // immediately after, in this same main-actor turn. With no `onShow` (the
                // default) no host time is taken for a frame.
                let hostTime = CACurrentMediaTime()
                view.show(frame)
                onShow(frame, hostTime)
            } else {
                view.show(frame)
            }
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
            context.coordinator.attach(
                view, engine: engine, showsFrameRate: showsFrameRate, onShow: onShow)
            return view
        }

        /// Follows a change of engine or of the overlay setting.
        public func updateNSView(_ nsView: NSView, context: Context) {
            guard let view = nsView as? AvatarLayerView else { return }
            context.coordinator.attach(
                view, engine: engine, showsFrameRate: showsFrameRate, onShow: onShow)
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
            context.coordinator.attach(
                view, engine: engine, showsFrameRate: showsFrameRate, onShow: onShow)
            return view
        }

        /// Follows a change of engine or of the overlay setting.
        public func updateUIView(_ uiView: UIView, context: Context) {
            guard let view = uiView as? AvatarLayerView else { return }
            context.coordinator.attach(
                view, engine: engine, showsFrameRate: showsFrameRate, onShow: onShow)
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

/// Shows a frame: the layer's contents become the frame's IOSurface.
@MainActor
private func setContents(of layer: CALayer?, to frame: AvatarFrame) {
    guard let layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() {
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
