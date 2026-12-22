import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

enum Images {
    private static let maxBytes = 16 * 1024 * 1024
    private static let maxPixels = 16 * 1024 * 1024
    private static let invalid = DecisionError("backend_error", "The backend returned an invalid screenshot.", "Use a PNG or JPEG of at most 16 MiB, or use --visual off.")

    static func png(_ data: Data, mime: String = "image/png") throws -> Data {
        guard data.count <= maxBytes else { throw invalid }
        let type: UTType
        switch mime {
        case "image/png":
            type = .png
            try data.withUnsafeBytes { bytes in
                _ = try pngDimensions(bytes)
                try checkChunks(bytes)
            }
        case "image/jpeg":
            type = .jpeg
            guard data.starts(with: [0xff, 0xd8]), data.suffix(2).elementsEqual([0xff, 0xd9]) else { throw invalid }
        default: throw invalid
        }

        // Read metadata without decoding the raster. ImageIO can otherwise allocate a very
        // large bitmap for a small compressed input, or defer discovering a decode failure.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetType(source) as String? == type.identifier, CGImageSourceGetStatus(source) == .statusComplete,
            CGImageSourceGetCount(source) == 1, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0, width <= maxPixels / height,
            let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            image.width == width, image.height == height
        else { throw invalid }
        if type == .png { return data }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw invalid }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), output.length <= maxBytes else { throw invalid }
        return output as Data
    }

    // Captures have already passed png(_:mime:). Repeated provider requests need only IHDR.
    static func validateJev(_ png: Data) throws {
        let hint = "Use a PNG of at most 16 MiB and 280–1568 pixels per side, or use --visual off."
        guard png.count <= maxBytes else { throw DecisionError("unsupported", "Jev screenshot exceeds the 16 MiB PNG limit.", hint) }
        let (width, height) = try png.withUnsafeBytes { try pngDimensions($0) }
        let range = 280...1568
        guard range.contains(width), range.contains(height) else { throw DecisionError("unsupported", "Jev requires 280–1568 pixels per side; screenshot is \(width)×\(height).", hint) }
    }

    private static func pngDimensions(_ bytes: UnsafeRawBufferPointer) throws -> (Int, Int) {
        guard bytes.count >= 24, bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), bytes.pngInteger(at: 8) == 13, bytes[12..<16].elementsEqual("IHDR".utf8) else { throw invalid }
        let width = bytes.pngInteger(at: 16)
        let height = bytes.pngInteger(at: 20)
        guard width > 0, height > 0 else { throw invalid }
        return (width, height)
    }

    // ImageIO tolerates trailing bytes and can ignore a bad ancillary chunk. Require an
    // intact, checksummed stream ending at IEND before passing through the original bytes.
    private static func checkChunks(_ bytes: UnsafeRawBufferPointer) throws {
        let base = bytes.bindMemory(to: UInt8.self).baseAddress
        var offset = 8
        var hasPixels = false
        while offset + 12 <= bytes.count {
            let length = bytes.pngInteger(at: offset)
            let end = offset + 8 + length
            guard end + 4 <= bytes.count, crc32(0, base?.advanced(by: offset + 4), uInt(length + 4)) == bytes.pngInteger(at: end) else { throw invalid }
            let type = bytes[(offset + 4)..<(offset + 8)]
            if offset != 8, type.elementsEqual("IHDR".utf8) { throw invalid }
            if length > 0, type.elementsEqual("IDAT".utf8) { hasPixels = true }
            if type.elementsEqual("IEND".utf8) {
                guard hasPixels, length == 0, end + 4 == bytes.count else { throw invalid }
                return
            }
            offset = end + 4
        }
        throw invalid
    }
}

extension UnsafeRawBufferPointer { fileprivate func pngInteger(at offset: Int) -> Int { Int(loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian) } }
