import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Makes any picture the system can read (PNG, JPEG, HEIC, WebP, GIF, TIFF…) into the JPEG the
/// app uploads: at most 2048 px on its longer side, upright, no location or camera metadata.
public enum ImageDownsizer {
    public static let maxPixel = 2048

    /// The JPEG, or nil when the data is not a picture ImageIO can read.
    public static func jpeg(from data: Data, maxPixel: Int = ImageDownsizer.maxPixel, quality: Double = 0.8) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        // The thumbnail call decodes straight to the target size (never the full bitmap) and applies
        // the EXIF orientation; an image already smaller is kept at its own size.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        // Only the pixels are written: no properties of the source (GPS, device, dates) are copied.
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// `IMG_0042.HEIC` → `IMG_0042.jpg` (the upload is always a JPEG).
    public static func jpegName(_ name: String?) -> String {
        let base = (name ?? "").split(separator: "/").last.map(String.init) ?? ""
        let stem = base.split(separator: ".", omittingEmptySubsequences: false).dropLast().joined(separator: ".")
        let kept = (stem.isEmpty ? base : stem).trimmingCharacters(in: .whitespaces)
        return (kept.isEmpty ? "image" : kept) + ".jpg"
    }
}
