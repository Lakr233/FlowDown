import CoreGraphics
@testable import FlowDown
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

private func imageProperties(of data: Data) -> [CFString: Any]? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
}

private func imagePixelSize(of data: Data) -> CGSize? {
    guard let props = imageProperties(of: data), let w = props[kCGImagePropertyPixelWidth] as? NSNumber, let h = props[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
    return CGSize(width: w.doubleValue, height: h.doubleValue)
}

struct ImageAttachmentProcessorTests {
    private func processEncoded(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) throws -> (raw: Data, result: ImageAttachmentProcessor.Result) {
        let data = try #require(encode(image, as: type, properties: properties))
        return (data, try #require(ImageAttachmentProcessor.process(data: data)))
    }

    @Test
    func processing_scalesFormatsBakesOrientationStripsMetadataAndRejectsGarbage() throws {
        let (largeRaw, large) = try processEncoded(makeImage(width: 4032, height: 3024), as: .jpeg)
        #expect(large.pixelSize == CGSize(width: 2048, height: 1536) && imagePixelSize(of: large.data) == CGSize(width: 2048, height: 1536) && large.fileExtension == "jpeg" && large.data.count < largeRaw.count)

        let (_, small) = try processEncoded(makeImage(width: 640, height: 480), as: .jpeg)
        #expect(imagePixelSize(of: small.data) == CGSize(width: 640, height: 480))

        if let heicData = encode(makeImage(width: 4032, height: 3024), as: .heic) {
            let heic = try #require(ImageAttachmentProcessor.process(data: heicData))
            #expect(heic.fileExtension == "jpeg" && imageType(of: heic.data) == .jpeg && max(heic.pixelSize.width, heic.pixelSize.height) == 2048)
        }

        let (_, rotated) = try processEncoded(makeImage(width: 300, height: 200), as: .jpeg, properties: [kCGImagePropertyOrientation: 6])
        let orientation = imageProperties(of: rotated.data)?[kCGImagePropertyOrientation] as? NSNumber
        #expect(imagePixelSize(of: rotated.data) == CGSize(width: 200, height: 300) && (orientation == nil || orientation?.intValue == 1))

        let (taggedRaw, tagged) = try processEncoded(makeImage(width: 800, height: 600), as: .jpeg, properties: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.33, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 122.03, kCGImagePropertyGPSLongitudeRef: "W"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:01 10:00:00", kCGImagePropertyExifLensModel: "Test Lens"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "secret"],
        ])
        #expect(try #require(imageProperties(of: taggedRaw))[kCGImagePropertyGPSDictionary] != nil)
        let stripped = try #require(imageProperties(of: tagged.data))
        let exif = stripped[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(stripped[kCGImagePropertyGPSDictionary] == nil && stripped[kCGImagePropertyTIFFDictionary] == nil && stripped[kCGImagePropertyIPTCDictionary] == nil && exif?[kCGImagePropertyExifDateTimeOriginal] == nil && exif?[kCGImagePropertyExifLensModel] == nil)

        let (_, translucent) = try processEncoded(makeImage(width: 600, height: 400, clearCorner: true), as: .png)
        #expect(translucent.fileExtension == "png" && imageType(of: translucent.data) == .png)

        let (_, opaquePNG) = try processEncoded(makeImage(width: 3000, height: 2000, alpha: true), as: .png)
        #expect(opaquePNG.fileExtension == "jpeg" && imageType(of: opaquePNG.data) == .jpeg)

        let (tinyRaw, tiny) = try processEncoded(makeImage(width: 64, height: 64), as: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.1])
        #expect(tiny.data.count <= tinyRaw.count)

        let decoded = try #require(ImageAttachmentProcessor.process(image: UIImage(cgImage: makeImage(width: 3000, height: 1000), scale: 1, orientation: .right)))
        #expect(imagePixelSize(of: decoded.data) == CGSize(width: 683, height: 2048))

        let garbage = Data("not an image".utf8)
        #expect(ImageAttachmentProcessor.process(data: garbage) == nil && ImageAttachmentProcessor.process(data: Data()) == nil && !garbage.isImageData)
    }

    private func makeImage(width: Int, height: Int, alpha: Bool = false, clearCorner: Bool = false) -> CGImage {
        let info: CGImageAlphaInfo = (alpha || clearCorner) ? .premultipliedLast : .noneSkipLast
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0 ..< 64 {
            let f = CGFloat(index) / 64
            ctx.setFillColor(red: f, green: 1 - f, blue: 0.3, alpha: 1)
            ctx.fill(CGRect(x: CGFloat(width) * f, y: CGFloat(height) * (1 - f) / 2, width: CGFloat(width) / 32, height: CGFloat(height) / 3))
        }
        if clearCorner { ctx.clear(CGRect(x: 0, y: 0, width: width / 4, height: height / 4)) }
        return ctx.makeImage()!
    }

    private func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) -> Data? {
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        return CGImageDestinationFinalize(dest) && output.length > 0 ? output as Data : nil
    }

    private func imageType(of data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let raw = CGImageSourceGetType(source) else { return nil }
        return UTType(raw as String)
    }
}

@MainActor
struct ImageAttachmentPreviewTests {
    @Test(arguments: [
        (CGSize(width: 4000, height: 3000), CGFloat(1), CGSize(width: 480, height: 360)),
        (CGSize(width: 400, height: 800), CGFloat(3), CGSize(width: 240, height: 480)),
        (CGSize(width: 200, height: 100), CGFloat(1), CGSize(width: 200, height: 100)),
    ])
    func imageAttachment_previewStaysWithinThePixelLimit(sample: (size: CGSize, scale: CGFloat, previewPixelSize: CGSize)) async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = sample.scale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: sample.size, format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: sample.size))
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: sample.size.width / 2, height: sample.size.height / 2))
        }
        let storage = TemporaryStorage(id: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage.storageDir) }
        let attachment = try #require(await RichEditorView.Object.Attachment.makeImageAttachment(image: image, storage: storage))
        let picture = try #require(ImageAttachmentProcessor.process(image: image))
        #expect(imagePixelSize(of: attachment.previewImage) == sample.previewPixelSize && imagePixelSize(of: attachment.imageRepresentation) == picture.pixelSize)
        #expect(try Data(contentsOf: storage.absoluteURL(attachment.storageSuffix)) == attachment.imageRepresentation)
    }
}
