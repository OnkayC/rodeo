import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import zlib

@testable import Decisions

struct ImagesTests {
    private func fixture(_ type: UTType, width: Int, height: Int) throws -> Data {
        let context = try #require(
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func jpegBecomesPNGWithoutChangingClickCoordinates() throws {
        let jpeg = try fixture(.jpeg, width: 7, height: 3)
        let png = try Images.png(jpeg, mime: "image/jpeg")
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 7)
        #expect(image.height == 3)
        #expect(throws: DecisionError.self) { try Images.png(jpeg) }
        #expect(throws: DecisionError.self) { try Images.png(png, mime: "image/jpeg") }
        #expect(throws: DecisionError.self) { try Images.png(jpeg.dropLast(2), mime: "image/jpeg") }
    }

    @Test func invalidImagesAndMIMETypesDoNotLeakPayloads() throws {
        var broken = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10])
        broken.append(contentsOf: "JFIF\0private-screenshot".utf8)
        broken.append(contentsOf: [0xff, 0xd9])
        let png = try fixture(.png, width: 1, height: 1)
        for (mime, bytes) in [("image/jpeg", broken), ("image/private-type", png)] {
            let error = try #require(throws: DecisionError.self) { try Images.png(bytes, mime: mime) }
            #expect(error.code == "backend_error")
            #expect(!error.message.contains("private"))
            #expect(!error.hint.contains("private"))
        }
    }

    @Test func pngRequiresIntactChunksAndNoTrailingData() throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        #expect(try Images.png(png) == png)
        var badCRC = png
        badCRC[badCRC.endIndex - 1] ^= 1
        for corrupt in [Data("not a png".utf8), png.prefix(24), png.dropLast(), png + Data([0]), badCRC] { #expect(throws: DecisionError.self) { try Images.png(corrupt) } }
    }

    @Test func rejectsSmallCompressedImagesWithOversizedRasters() throws {
        let png = try fixture(.png, width: 4097, height: 4096)
        try #require(png.count < 16 * 1024 * 1024)
        #expect(throws: DecisionError.self) { try Images.png(png) }
    }

    @Test func jevBoundsAreInclusiveAndApplyToEachSideOnlyForJev() throws {
        for (width, height) in [(280, 1568), (1568, 280), (279, 280), (280, 279), (1569, 280), (280, 1569)] {
            let input = try fixture(.png, width: width, height: height)
            let png = try Images.png(input)
            #expect(png == input)
            if (width, height) == (280, 1568) || (width, height) == (1568, 280) {
                try Images.validateJev(png)
            } else {
                let error = try #require(throws: DecisionError.self) { try Images.validateJev(png) }
                #expect(error.code == "unsupported")
                #expect(error.message.contains("\(width)×\(height)"))
            }
        }
    }

    @Test func byteLimitAppliesBeforeUpload() throws {
        let image = try fixture(.png, width: 280, height: 280)
        // Add a private ancillary chunk before IEND so the byte count is the only violation.
        func padded(to size: Int) -> Data {
            let length = size - image.count - 12
            var png = image.dropLast(12)
            png.reserveCapacity(size)
            withUnsafeBytes(of: UInt32(length).bigEndian) { png.append(contentsOf: $0) }
            let start = png.count
            png.append(contentsOf: "paDd".utf8)
            png.count += length
            let checksum = png.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress?.advanced(by: start), uInt(length + 4)) }
            withUnsafeBytes(of: UInt32(checksum).bigEndian) { png.append(contentsOf: $0) }
            png.append(image.suffix(12))
            return png
        }
        let limit = 16 * 1024 * 1024
        try Images.validateJev(Images.png(padded(to: limit)))
        let oversized = padded(to: limit + 1)
        let error = try #require(throws: DecisionError.self) { try Images.validateJev(oversized) }
        #expect(error.code == "unsupported")
        #expect(error.message.contains("16 MiB"))
        #expect(throws: DecisionError.self) { try Images.png(oversized) }
    }
}
