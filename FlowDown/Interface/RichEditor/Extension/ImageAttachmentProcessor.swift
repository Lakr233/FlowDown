import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

enum ImageAttachmentProcessor {
    static let maxPixelSize = 2048
    static let jpegCompressionQuality: CGFloat = 0.8
    static let previewPixelSize = 480
    static let previewCompressionQuality: CGFloat = 0.7

    struct Result: Sendable {
        let data: Data
        let fileExtension: String
        let pixelSize: CGSize
    }

    static func process(data: Data) -> Result? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = thumbnail(from: source, maxPixelSize: maxPixelSize, cacheImmediately: true)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelSize = CGSize(width: image.width, height: image.height)
        guard let encoded = encode(image, hasAlpha: image.hasTranslucentPixels) else { return nil }
        guard encoded.data.count >= data.count,
              max(pixelSize.width, pixelSize.height) <= CGFloat(maxPixelSize),
              metadataIsClean(properties),
              let original = originalPayload(source: source, data: data, pixelSize: pixelSize)
        else { return encoded }
        return original
    }

    static func process(image: UIImage) -> Result? {
        guard let source = image.cgImage else { return nil }
        let hasAlpha = source.hasTranslucentPixels
        let size: CGSize = switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored: CGSize(width: source.height, height: source.width)
        default: CGSize(width: source.width, height: source.height)
        }
        let longest = max(size.width, size.height)
        let scale = longest > CGFloat(maxPixelSize) ? CGFloat(maxPixelSize) / longest : 1
        let target = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !hasAlpha
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
        return rendered.cgImage.flatMap { encode($0, hasAlpha: hasAlpha) }
    }

    /// The MIME type of JPEG or PNG bytes, read from their signature. Other formats return nil.
    static func sendableMimeType(of data: Data) -> String? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        return nil
    }

    /// Whether stored bytes can go into a request as they are: an upright JPEG or PNG without camera or location metadata,
    /// which is what `process(data:)` produces. Pictures stored before it existed can still be camera photos.
    static func isSendableAsStored(_ data: Data) -> Bool {
        guard sendableMimeType(of: data) != nil, let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return false }
        return metadataIsClean(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    /// The bytes a request carries for a stored image. Clean JPEG and PNG go as they are. Anything else, including a photo
    /// with location or camera metadata, becomes a full-size upright PNG without metadata, the same bytes every time.
    static func sendablePayload(for data: Data) -> (data: Data, mimeType: String)? {
        if isSendableAsStored(data), let mimeType = sendableMimeType(of: data) { return (data, mimeType) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              let image = thumbnail(from: source, maxPixelSize: max(width, height, 1)),
              let png = writeImage(image, as: .png)
        else { return nil }
        return (png, "image/png")
    }

    static func previewData(for data: Data) -> Data? {
        jpegThumbnail(from: data, maxPixelSize: previewPixelSize, quality: previewCompressionQuality)
    }

    static func jpegThumbnail(from data: Data, maxPixelSize: Int, quality: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let preview = thumbnail(from: source, maxPixelSize: maxPixelSize)
        else { return nil }
        return writeImage(preview, as: .jpeg, quality: quality)
    }

    private static func thumbnail(from source: CGImageSource, maxPixelSize: Int, cacheImmediately: Bool = false) -> CGImage? {
        var options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if cacheImmediately { options[kCGImageSourceShouldCacheImmediately] = true }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func writeImage(_ image: CGImage, as type: UTType, quality: CGFloat? = nil) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        return CGImageDestinationFinalize(destination) ? (output as Data) : nil
    }

    private static func encode(_ image: CGImage, hasAlpha: Bool) -> Result? {
        guard let data = writeImage(image, as: hasAlpha ? .png : .jpeg, quality: hasAlpha ? nil : jpegCompressionQuality) else { return nil }
        return Result(data: data, fileExtension: hasAlpha ? "png" : "jpeg", pixelSize: CGSize(width: image.width, height: image.height))
    }

    private static func originalPayload(source: CGImageSource, data: Data, pixelSize: CGSize) -> Result? {
        guard CGImageSourceGetCount(source) == 1, let rawType = CGImageSourceGetType(source), let type = UTType(rawType as String),
              let ext = (type == .jpeg ? "jpeg" : type == .png ? "png" : nil)
        else { return nil }
        return Result(data: data, fileExtension: ext, pixelSize: pixelSize)
    }

    private static func metadataIsClean(_ properties: [CFString: Any]?) -> Bool {
        guard let properties, ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1 else { return false }
        let forbidden: [CFString] = [kCGImagePropertyGPSDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary, "{XMP}" as CFString, "{MakerApple}" as CFString]
        guard !forbidden.contains(where: { properties[$0] != nil }) else { return false }
        guard let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else { return true }
        let identifying: [CFString] = [
            kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifLensModel,
            kCGImagePropertyExifLensMake, kCGImagePropertyExifUserComment, kCGImagePropertyExifBodySerialNumber,
            kCGImagePropertyExifCameraOwnerName, kCGImagePropertyExifImageUniqueID,
        ]
        return !identifying.contains { exif[$0] != nil }
    }
}

extension Data {
    var isImageData: Bool {
        !isEmpty && CGImageSourceCreateWithData(self as CFData, nil).map { CGImageSourceGetCount($0) > 0 } == true
    }
}

extension CGImage {
    var hasTranslucentPixels: Bool {
        let alphaCases: [CGImageAlphaInfo] = [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly]
        guard alphaCases.contains(alphaInfo), width > 0, height > 0 else { return false }
        var alpha = [UInt8](repeating: 0, count: width * height)
        let drawn = alpha.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ) else { return false }
            context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return !drawn || alpha.contains { $0 < 255 }
    }
}
