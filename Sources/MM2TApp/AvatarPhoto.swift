import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A local, orientation-corrected image and its crop. Coordinates start at the top left.
public struct AvatarPhoto: Sendable {
    public static let zoomRange: ClosedRange<CGFloat> = 1...4
    public let image: CGImage
    public private(set) var zoom: CGFloat = 1
    private var center: CGPoint

    public init(url: URL) throws {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        self.init(image: image)
    }

    init(image: CGImage) {
        self.image = image
        center = CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2)
    }

    public var isDefault: Bool {
        zoom == 1 && center.x == CGFloat(image.width) / 2 && center.y == CGFloat(image.height) / 2
    }

    public func reset() -> Self { Self(image: image) }

    private var side: CGFloat { CGFloat(min(image.width, image.height)) / zoom }

    /// Movement is relative to the displayed crop diameter, independent of screen and output scale.
    public func adjusted(zoom: CGFloat, drag: CGSize = .zero, diameter: CGFloat = 1) -> Self {
        var result = self
        result.zoom = min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        let radius = result.side / 2
        let scale = result.side / max(1, diameter)
        result.center.x = min(max(center.x - drag.width * scale, radius), CGFloat(image.width) - radius)
        result.center.y = min(max(center.y - drag.height * scale, radius), CGFloat(image.height) - radius)
        return result
    }

    /// The preview and the encoder both lay out the entire photo relative to the same crop square.
    public func imageFrame(diameter: CGFloat) -> CGRect {
        let scale = diameter / side
        return CGRect(x: diameter / 2 - center.x * scale, y: diameter / 2 - center.y * scale,
                      width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
    }

    /// Encode only the selected square. A fresh bitmap excludes the filename and source metadata.
    public func jpeg() throws -> Data {
        let size = 512
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        let diameter = CGFloat(size)
        var frame = imageFrame(diameter: diameter)
        frame.origin.y = diameter - frame.maxY // Core Graphics draws from the bottom left.
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: diameter, height: diameter))
        context.interpolationQuality = .high
        context.draw(image, in: frame)

        let data = NSMutableData()
        guard let square = context.makeImage(),
              let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(encoder, square, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
