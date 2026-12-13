import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

struct EPUBImage {
    let bytes: Data
    let width: Int
    let height: Int
    let fileExtension: String
    let mime: String

    init(_ bytes: Data, page: Int) throws {
        let unsupported = DownloadEPUBError.unsupportedImage(page)
        let png = bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        let jpeg = bytes.starts(with: [255, 216, 255])
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...20_000).contains(w), (1...20_000).contains(h), w * h <= 100_000_000 else { throw unsupported }
        let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        width = rotated ? h : w
        height = rotated ? w : h
        if jpeg {
            self.bytes = bytes
            fileExtension = "jpg"
            mime = "image/jpeg"
            return
        }
        if png {
            self.bytes = bytes
            fileExtension = "png"
            mime = "image/png"
            return
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h)
        ] as CFDictionary
        let output = NSMutableData()
        guard let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.png" as CFString, 1, nil) else {
            throw unsupported
        }
        CGImageDestinationAddImage(destination, bitmap, nil)
        guard CGImageDestinationFinalize(destination) else { throw unsupported }
        self.bytes = output as Data
        #else
        // Linux exercises offline PNG packaging against the synthetic fixture.
        // Apple platforms validate and decode with the same image stack as the reader.
        guard png, bytes.count >= 24, bytes[12..<16].elementsEqual([73, 72, 68, 82]) else { throw unsupported }
        width = bytes[16..<20].reduce(0) { ($0 << 8) | Int($1) }
        height = bytes[20..<24].reduce(0) { ($0 << 8) | Int($1) }
        guard (1...20_000).contains(width), (1...20_000).contains(height), width * height <= 100_000_000 else { throw unsupported }
        self.bytes = bytes
        #endif
        fileExtension = "png"
        mime = "image/png"
    }
}
