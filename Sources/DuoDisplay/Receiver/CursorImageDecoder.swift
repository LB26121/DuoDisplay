import Foundation
import CoreGraphics
import ImageIO

/// The pointer image the MacBook sends (cursorImage) before it reaches the screen. Only a plain
/// PNG of pointer size gets through: ImageIO would otherwise decode any of the many image formats
/// it knows, and every one of those decoders is attack surface for data from the other Mac.
enum CursorImageDecoder {
    /// Pixels per side. The MacBook renders the pointer at 2× (large accessibility pointers included).
    static let maxPixels = 1024
    /// Points per side, and the most a PNG may weigh.
    static let maxPoints = 512.0
    static let maxBytes = 1_000_000

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// The decoded image, or nil unless `data` is a single PNG image of at most `maxPixels` per side.
    static func decode(_ data: Data) -> CGImage? {
        guard data.count > pngSignature.count, data.count <= maxBytes,
              data.prefix(pngSignature.count).elementsEqual(pngSignature) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceTypeIdentifierHint: "public.png",
                                        kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              CGImageSourceGetType(source).map({ $0 as String }) == "public.png",
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...maxPixels).contains(width), (1...maxPixels).contains(height) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Size in points (positive, at most `maxPoints`) and a hotspot inside it.
    static func isValid(size: CGSize, hotspot: CGPoint) -> Bool {
        guard size.width.isFinite, size.height.isFinite, hotspot.x.isFinite, hotspot.y.isFinite,
              size.width > 0, size.height > 0, size.width <= maxPoints, size.height <= maxPoints else { return false }
        return (0...size.width).contains(hotspot.x) && (0...size.height).contains(hotspot.y)
    }
}
