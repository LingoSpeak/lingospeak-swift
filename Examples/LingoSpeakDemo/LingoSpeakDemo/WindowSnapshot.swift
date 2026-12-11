import AppKit
import CoreImage
import CoreVideo
import IOSurface
import UniformTypeIdentifiers

/// Writes a window's content view to a PNG, as a fallback for `screencapture`.
///
/// AppKit's display cache draws the view hierarchy, but not pictures that a layer holds directly as
/// its contents, which is how the avatar view shows frames. Those are drawn on top, at their place
/// in the window.
///
/// A sandboxed app can create files only in its container, but it can write to descriptors it was
/// given: `--snapshot /dev/fd/3 3>shot.png` writes the PNG through descriptor 3.
@MainActor
enum WindowSnapshot {
    enum Failure: Error, LocalizedError {
        case noContentView
        case noBitmap
        case noImage
        case encode(URL)

        var errorDescription: String? {
            switch self {
            case .noContentView: return "the window has no content view"
            case .noBitmap: return "the content view could not be cached"
            case .noImage: return "the snapshot could not be drawn"
            case .encode(let url): return "the PNG could not be written to \(url.path)"
            }
        }
    }

    /// Writes the content view of `window` to a PNG at `url`, creating the folder when needed.
    /// - Returns: The size of the PNG in pixels.
    @discardableResult
    static func write(_ window: NSWindow, to url: URL) throws -> CGSize {
        guard let view = window.contentView else { throw Failure.noContentView }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
            let cache = view.bitmapImageRepForCachingDisplay(in: bounds)
        else { throw Failure.noBitmap }
        view.cacheDisplay(in: bounds, to: cache)

        let width = cache.pixelsWide
        let height = cache.pixelsHigh
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw Failure.noImage }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(window.backgroundColor.cgColor)
        context.fill(canvas)
        if let base = cache.cgImage {
            context.draw(base, in: canvas)
        }
        drawPictureViews(in: view, root: view, scale: CGFloat(width) / bounds.width, into: context)

        guard let image = context.makeImage() else { throw Failure.noImage }
        let png = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                png as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.encode(url) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encode(url) }
        try store(png as Data, at: url)
        return CGSize(width: width, height: height)
    }

    /// Writes `data` to `url`: through the descriptor for `/dev/fd/N`, else atomically to a file,
    /// creating its folder when needed.
    private static func store(_ data: Data, at url: URL) throws {
        if url.path(percentEncoded: false).hasPrefix("/dev/fd/") {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            return
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Draws every visible view under `view` whose layer holds a picture, at its place in `root`.
    private static func drawPictureViews(
        in view: NSView, root: NSView, scale: CGFloat, into context: CGContext
    ) {
        guard !view.isHidden, view.alphaValue > 0 else { return }
        if let layer = view.layer, let image = picture(of: layer) {
            var rect = view.convert(view.bounds, to: root)
            if root.isFlipped {
                rect.origin.y = root.bounds.height - rect.maxY
            }
            let frame = CGRect(
                x: rect.minX * scale, y: rect.minY * scale,
                width: rect.width * scale, height: rect.height * scale)
            context.saveGState()
            context.clip(to: frame)
            context.draw(image, in: placement(of: image, in: frame, gravity: layer.contentsGravity))
            context.restoreGState()
        }
        for subview in view.subviews {
            drawPictureViews(in: subview, root: root, scale: scale, into: context)
        }
    }

    /// The picture a layer holds as its contents: a CGImage, an IOSurface or a pixel buffer.
    private static func picture(of layer: CALayer) -> CGImage? {
        guard let contents = layer.contents else { return nil }
        let object = contents as CFTypeRef
        let type = CFGetTypeID(object)
        if type == CGImage.typeID {
            return (object as! CGImage)
        }
        let ciImage: CIImage
        if type == IOSurfaceGetTypeID() {
            ciImage = CIImage(ioSurface: unsafeDowncast(object, to: IOSurfaceRef.self))
        } else if type == CVPixelBufferGetTypeID() {
            ciImage = CIImage(cvPixelBuffer: unsafeDowncast(object, to: CVPixelBuffer.self))
        } else {
            return nil
        }
        return CIContext().createCGImage(ciImage, from: ciImage.extent)
    }

    /// Where a layer's gravity puts its picture inside `frame`.
    private static func placement(of image: CGImage, in frame: CGRect, gravity: CALayerContentsGravity)
        -> CGRect
    {
        let size = CGSize(width: image.width, height: image.height)
        guard size.width > 0, size.height > 0 else { return frame }
        let fit = min(frame.width / size.width, frame.height / size.height)
        let fill = max(frame.width / size.width, frame.height / size.height)
        let factor: CGFloat
        switch gravity {
        case .resizeAspect: factor = fit
        case .resizeAspectFill: factor = fill
        default: return frame
        }
        let drawn = CGSize(width: size.width * factor, height: size.height * factor)
        return CGRect(
            x: frame.midX - drawn.width / 2, y: frame.midY - drawn.height / 2,
            width: drawn.width, height: drawn.height)
    }
}
