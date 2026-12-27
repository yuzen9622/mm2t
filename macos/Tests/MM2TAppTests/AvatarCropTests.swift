import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MM2TApp

struct AvatarCropTests {
    /// Four different corners reveal flipped coordinates as well as incorrect drag direction.
    private func quadrants(width: Int, height: Int) throws -> CGImage {
        let canvas = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let w = CGFloat(width) / 2, h = CGFloat(height) / 2
        for (index, shade) in [CGFloat(0.1), 0.35, 0.65, 0.9].enumerated() {
            canvas.setFillColor(gray: shade, alpha: 1)
            canvas.fill(CGRect(x: index.isMultiple(of: 2) ? 0 : w, y: index < 2 ? h : 0, width: w, height: h))
        }
        return try #require(canvas.makeImage())
    }

    @Test func zoomAndPanStayInsidePhotoAndResetRestoresCenter() throws {
        for (width, height) in [(1200, 600), (600, 1200), (513, 513), (4096, 47)] {
            let original = AvatarPhoto(image: try quadrants(width: width, height: height))
            #expect(original.isDefault)
            let full = original.adjusted(zoom: 10).imageFrame(diameter: 260)
            let zoomed = original.adjusted(zoom: 10, drag: CGSize(width: -full.width, height: full.height), diameter: 260)
            #expect(zoomed.zoom == AvatarPhoto.zoomRange.upperBound)
            let frame = zoomed.imageFrame(diameter: 260)
            #expect(abs(frame.maxX - 260) < 0.00001 && abs(frame.minY) < 0.00001)
            let reduced = zoomed.adjusted(zoom: 0)
            #expect(reduced.zoom == 1)
            let fit = reduced.imageFrame(diameter: 512)
            #expect(fit.minX <= 0.00001 && fit.minY <= 0.00001 && fit.maxX >= 511.99999 && fit.maxY >= 511.99999)
            #expect(zoomed.reset().imageFrame(diameter: 260) == original.imageFrame(diameter: 260))
        }
    }

    @Test func exportedCornersMatchTheCircularPreview() throws {
        let original = AvatarPhoto(image: try quadrants(width: 1200, height: 800))
        for (index, expected) in [26, 89, 166, 230].enumerated() {
            let drag = CGSize(width: index.isMultiple(of: 2) ? 300 : -300, height: index < 2 ? 200 : -200)
            let photo = original.adjusted(zoom: 2, drag: drag, diameter: 256)
            let preview = photo.imageFrame(diameter: 256)
            #expect(preview.minX == (index.isMultiple(of: 2) ? 0 : -512))
            #expect(preview.minY == (index < 2 ? 0 : -256))
            let source = try #require(CGImageSourceCreateWithData(try photo.jpeg() as CFData, nil))
            let output = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(output.width == 512 && output.height == 512)
            var sample: UInt8 = 0
            try withUnsafeMutableBytes(of: &sample) { bytes in
                let context = try #require(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                     bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                context.draw(output, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            #expect(abs(Int(sample) - expected) < 5)
        }
    }

    @Test func cameraOrientationIsAppliedBeforeEditingAndMetadataIsRemoved() throws {
        let url = try temporaryDirectory().appending(path: "portrait.jpg")
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try quadrants(width: 900, height: 600), [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(encoder))
        let photo = try AvatarPhoto(url: url)
        #expect(photo.image.width == 600 && photo.image.height == 900)
        let source = try #require(CGImageSourceCreateWithData(try photo.jpeg() as CFData, nil))
        let metadata = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(metadata[kCGImagePropertyOrientation] == nil)
        #expect(metadata[kCGImagePropertyGPSDictionary] == nil)
    }
}
