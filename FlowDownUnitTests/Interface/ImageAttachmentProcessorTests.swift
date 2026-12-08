//
//  ImageAttachmentProcessorTests.swift
//  FlowDownUnitTests
//

@testable import FlowDown
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

struct ImageAttachmentProcessorTests {
    @Test
    func largePicture_isDownscaledToTheLongestEdgeLimit() throws {
        let data = try #require(encode(makeImage(width: 4032, height: 3024), as: .jpeg))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(result.pixelSize == CGSize(width: 2048, height: 1536))
        #expect(pixelSize(of: result.data) == CGSize(width: 2048, height: 1536))
        #expect(result.fileExtension == "jpeg")
        #expect(result.data.count < data.count)
    }

    @Test
    func smallPicture_isNeverUpscaled() throws {
        let data = try #require(encode(makeImage(width: 640, height: 480), as: .jpeg))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(pixelSize(of: result.data) == CGSize(width: 640, height: 480))
    }

    @Test
    func heic_becomesJPEGWithinTheLimit() throws {
        let image = makeImage(width: 4032, height: 3024)
        // HEIC encoding is not available on every simulator, so skip when missing
        guard let data = encode(image, as: .heic) else { return }
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(result.fileExtension == "jpeg")
        #expect(type(of: result.data) == .jpeg)
        #expect(max(result.pixelSize.width, result.pixelSize.height) == 2048)
    }

    @Test
    func exifOrientation_isBakedIntoThePixels() throws {
        // stored landscape, tagged "rotate 90 degrees clockwise to display"
        let data = try #require(encode(
            makeImage(width: 300, height: 200),
            as: .jpeg,
            properties: [kCGImagePropertyOrientation: 6],
        ))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(pixelSize(of: result.data) == CGSize(width: 200, height: 300))
        let orientation = properties(of: result.data)?[kCGImagePropertyOrientation] as? NSNumber
        #expect(orientation == nil || orientation?.intValue == 1)
    }

    @Test
    func metadata_isStripped() throws {
        let data = try #require(encode(
            makeImage(width: 800, height: 600),
            as: .jpeg,
            properties: [
                kCGImagePropertyGPSDictionary: [
                    kCGImagePropertyGPSLatitude: 37.33,
                    kCGImagePropertyGPSLatitudeRef: "N",
                    kCGImagePropertyGPSLongitude: 122.03,
                    kCGImagePropertyGPSLongitudeRef: "W",
                ],
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFMake: "Apple",
                    kCGImagePropertyTIFFModel: "iPhone",
                ],
                kCGImagePropertyExifDictionary: [
                    kCGImagePropertyExifDateTimeOriginal: "2026:01:01 10:00:00",
                    kCGImagePropertyExifLensModel: "Test Lens",
                ],
                kCGImagePropertyIPTCDictionary: [
                    kCGImagePropertyIPTCCaptionAbstract: "secret",
                ],
            ],
        ))
        let before = try #require(properties(of: data))
        #expect(before[kCGImagePropertyGPSDictionary] != nil)

        let result = try #require(ImageAttachmentProcessor.process(data: data))
        let after = try #require(properties(of: result.data))

        #expect(after[kCGImagePropertyGPSDictionary] == nil)
        #expect(after[kCGImagePropertyTIFFDictionary] == nil)
        #expect(after[kCGImagePropertyIPTCDictionary] == nil)
        let exif = after[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
        #expect(exif?[kCGImagePropertyExifLensModel] == nil)
    }

    @Test
    func translucentPicture_staysPNG() throws {
        let data = try #require(encode(makeImage(width: 600, height: 400, clearCorner: true), as: .png))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(result.fileExtension == "png")
        #expect(type(of: result.data) == .png)
    }

    @Test
    func opaquePNG_becomesJPEG() throws {
        // an alpha channel that is opaque everywhere, as screenshots have
        let data = try #require(encode(makeImage(width: 3000, height: 2000, alpha: true), as: .png))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(result.fileExtension == "jpeg")
        #expect(type(of: result.data) == .jpeg)
    }

    @Test
    func cleanSmallPicture_keepsTheOriginalWhenReencodingIsBigger() throws {
        // a tiny JPEG already at low quality and without metadata
        let data = try #require(encode(
            makeImage(width: 64, height: 64),
            as: .jpeg,
            properties: [kCGImageDestinationLossyCompressionQuality: 0.1],
        ))
        let result = try #require(ImageAttachmentProcessor.process(data: data))

        #expect(result.data.count <= data.count)
    }

    @Test
    func decodedImage_isCappedAndOriented() throws {
        let cgImage = makeImage(width: 3000, height: 1000)
        let image = UIImage(cgImage: cgImage, scale: 1, orientation: .right)
        let result = try #require(ImageAttachmentProcessor.process(image: image))

        #expect(pixelSize(of: result.data) == CGSize(width: 683, height: 2048))
    }

    @Test
    func garbage_isRejected() {
        #expect(ImageAttachmentProcessor.process(data: Data("not an image".utf8)) == nil)
        #expect(ImageAttachmentProcessor.process(data: Data()) == nil)
        #expect(!Data("not an image".utf8).isImageData)
    }
}

private extension ImageAttachmentProcessorTests {
    func makeImage(width: Int, height: Int, alpha: Bool = false, clearCorner: Bool = false) -> CGImage {
        let info: CGImageAlphaInfo = (alpha || clearCorner) ? .premultipliedLast : .noneSkipLast
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: info.rawValue,
        )!
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // some detail so the encoders have work to do
        for index in 0 ..< 64 {
            let fraction = CGFloat(index) / 64
            context.setFillColor(red: fraction, green: 1 - fraction, blue: 0.3, alpha: 1)
            context.fill(CGRect(
                x: CGFloat(width) * fraction,
                y: CGFloat(height) * (1 - fraction) / 2,
                width: CGFloat(width) / 32,
                height: CGFloat(height) / 3,
            ))
        }
        if clearCorner {
            context.clear(CGRect(x: 0, y: 0, width: width / 4, height: height / 4))
        }
        return context.makeImage()!
    }

    func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }

    func properties(of data: Data) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }

    func pixelSize(of data: Data) -> CGSize? {
        guard let properties = properties(of: data),
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber
        else { return nil }
        return CGSize(width: width.doubleValue, height: height.doubleValue)
    }

    func type(of data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceGetType(source)
        else { return nil }
        return UTType(raw as String)
    }
}
