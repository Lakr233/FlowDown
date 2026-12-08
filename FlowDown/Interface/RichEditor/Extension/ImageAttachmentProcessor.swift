//
//  ImageAttachmentProcessor.swift
//  RichEditor
//

import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Normalizes a picture that is about to be attached to a message.
///
/// Every newly added attachment goes through this type, whichever entry point
/// produced it. The longest edge is capped at `maxPixelSize`, smaller pictures
/// keep their own size, and the EXIF orientation is baked into the pixels. The
/// output bytes are always produced from the decoded image, so EXIF, GPS, TIFF,
/// maker notes, XMP and IPTC are dropped instead of copied along. Pictures with
/// a real alpha channel become PNG, everything else JPEG at
/// `jpegCompressionQuality`.
enum ImageAttachmentProcessor {
    /// Longest edge of an attached picture, in pixels.
    static let maxPixelSize = 2048
    static let jpegCompressionQuality: CGFloat = 0.8
    /// Longest edge of the preview kept in the attachment bar.
    static let previewPixelSize = 480
    static let previewCompressionQuality: CGFloat = 0.7

    struct Result: Sendable {
        let data: Data
        /// `jpeg` or `png`.
        let fileExtension: String
        let pixelSize: CGSize
    }

    // MARK: - Encoded data

    /// Processes encoded image data. The picture is decoded straight into the
    /// downscaled bitmap by ImageIO, so a large photo is never held in memory as
    /// a `UIImage` at its full size.
    static func process(data: Data) -> Result? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else { return nil }

        let pixelSize = CGSize(width: image.width, height: image.height)
        let hasAlpha = image.hasTranslucentPixels
        guard let encoded = encode(image, hasAlpha: hasAlpha) else { return nil }

        // Re-encoding sometimes makes an already small picture bigger: a JPEG
        // gains a generation of noise, a PNG a fresh compression pass. The
        // original bytes are kept then, but only when they carry nothing that
        // would have to be stripped and the pixels did not need scaling or
        // rotating. ImageIO has no reliable way to drop metadata without
        // re-encoding (CGImageDestinationCopyImageSource keeps EXIF and GPS),
        // so a picture that still has metadata always takes the re-encoded,
        // metadata-free bytes, even when they are a little bigger.
        guard encoded.data.count >= data.count,
              max(pixelSize.width, pixelSize.height) <= CGFloat(maxPixelSize),
              metadataIsClean(properties),
              let original = originalPayload(source: source, data: data, pixelSize: pixelSize)
        else { return encoded }
        return original
    }

    // MARK: - Decoded image

    /// Processes a picture that is already decoded: the camera, the pasteboard
    /// and PDF pages hand over a `UIImage` instead of file data. It is drawn
    /// once at the target size, which applies its orientation and leaves the
    /// pixels free of metadata.
    static func process(image: UIImage) -> Result? {
        guard let source = image.cgImage else { return nil }
        let hasAlpha = source.hasTranslucentPixels
        let size = orientedPixelSize(of: image, source: source)
        let longest = max(size.width, size.height)
        let scale = longest > CGFloat(maxPixelSize) ? CGFloat(maxPixelSize) / longest : 1
        let target = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded()),
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !hasAlpha
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let drawn = rendered.cgImage else { return nil }
        return encode(drawn, hasAlpha: hasAlpha)
    }

    // MARK: - Preview

    /// A small JPEG for the attachment bar, taken from the processed bytes so
    /// the full picture is not decoded again for the thumbnail.
    static func previewData(for data: Data) -> Data? {
        jpegThumbnail(from: data, maxPixelSize: previewPixelSize, quality: previewCompressionQuality)
    }

    /// A downscaled, upright JPEG of the encoded picture, decoded straight to
    /// the requested size by ImageIO. Metadata is not carried over.
    static func jpegThumbnail(from data: Data, maxPixelSize: Int, quality: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil,
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            preview,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary,
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Encoding

    private static func encode(_ image: CGImage, hasAlpha: Bool) -> Result? {
        let type: UTType = hasAlpha ? .png : .jpeg
        var properties: [CFString: Any] = [:]
        if !hasAlpha {
            properties[kCGImageDestinationLossyCompressionQuality] = jpegCompressionQuality
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            type.identifier as CFString,
            1,
            nil,
        ) else { return nil }
        let options: CFDictionary? = properties.isEmpty ? nil : (properties as CFDictionary)
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }

        return Result(
            data: output as Data,
            fileExtension: hasAlpha ? "png" : "jpeg",
            pixelSize: CGSize(width: image.width, height: image.height),
        )
    }

    // MARK: - Metadata

    private static func originalPayload(
        source: CGImageSource,
        data: Data,
        pixelSize: CGSize,
    ) -> Result? {
        // only formats every provider accepts, and no animations
        guard CGImageSourceGetCount(source) == 1,
              let rawType = CGImageSourceGetType(source),
              let type = UTType(rawType as String)
        else { return nil }
        let fileExtension: String
        switch type {
        case .jpeg: fileExtension = "jpeg"
        case .png: fileExtension = "png"
        default: return nil
        }
        return Result(data: data, fileExtension: fileExtension, pixelSize: pixelSize)
    }

    /// Whether the picture can be kept as it is: upright and without anything
    /// that identifies the device, the moment or the place it was taken.
    private static func metadataIsClean(_ properties: [CFString: Any]?) -> Bool {
        guard let properties else { return false }
        guard orientation(of: properties) == 1 else { return false }
        guard properties[kCGImagePropertyGPSDictionary] == nil,
              properties[kCGImagePropertyTIFFDictionary] == nil,
              properties[kCGImagePropertyIPTCDictionary] == nil,
              properties["{XMP}" as CFString] == nil,
              properties["{MakerApple}" as CFString] == nil
        else { return false }

        guard let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
            return true
        }
        let identifying: [CFString] = [
            kCGImagePropertyExifDateTimeOriginal,
            kCGImagePropertyExifDateTimeDigitized,
            kCGImagePropertyExifLensModel,
            kCGImagePropertyExifLensMake,
            kCGImagePropertyExifUserComment,
            kCGImagePropertyExifBodySerialNumber,
            kCGImagePropertyExifCameraOwnerName,
            kCGImagePropertyExifImageUniqueID,
        ]
        return !identifying.contains { exif[$0] != nil }
    }

    private static func orientation(of properties: [CFString: Any]?) -> Int {
        (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    }

    // MARK: - Geometry

    private static func orientedPixelSize(of image: UIImage, source: CGImage) -> CGSize {
        let width = CGFloat(source.width)
        let height = CGFloat(source.height)
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            return CGSize(width: height, height: width)
        default:
            return CGSize(width: width, height: height)
        }
    }
}

extension Data {
    /// Whether ImageIO can decode these bytes as a picture.
    var isImageData: Bool {
        guard !isEmpty, let source = CGImageSourceCreateWithData(self as CFData, nil) else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }
}

private extension CGImageAlphaInfo {
    var hasAlphaChannel: Bool {
        switch self {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: true
        default: false
        }
    }
}

extension CGImage {
    /// Whether any pixel is not fully opaque. Many pictures, screenshots and
    /// renderer output among them, carry an alpha channel that is opaque
    /// everywhere; those are still encoded as JPEG.
    var hasTranslucentPixels: Bool {
        guard alphaInfo.hasAlphaChannel else { return false }
        let width = width
        let height = height
        guard width > 0, height > 0 else { return false }
        var alpha = [UInt8](repeating: 0, count: width * height)
        let drawn = alpha.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue,
            ) else { return false }
            context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        // when the alpha cannot be read, keep it to be safe
        guard drawn else { return true }
        return alpha.contains { $0 < 255 }
    }
}
