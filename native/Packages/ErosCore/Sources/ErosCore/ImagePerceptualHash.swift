import Foundation

/// The lowest spatial frequencies of a normalized 32 by 32 luminance image.
public struct ImagePerceptualHash: Codable, Hashable, Sendable {
    public static let distanceThreshold = 10
    private static let sampleSize = 32
    private static let frequencyCount = 8
    private static let basis: [[Double]] = (0..<frequencyCount).map { frequency in
        let scale = frequency == 0 ? 1 / sqrt(Double(sampleSize)) : sqrt(2 / Double(sampleSize))
        return (0..<sampleSize).map { sample in
            scale * cos(Double(frequency) * .pi * (Double(sample) + 0.5) / Double(sampleSize))
        }
    }

    public let bits: UInt64

    public init(bits: UInt64) { self.bits = bits }

    public var hexadecimal: String {
        let text = String(bits, radix: 16)
        return String(repeating: "0", count: 16 - text.count) + text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard text.utf8.count == 16, let value = UInt64(text, radix: 16) else { throw AppError.invalidInput }
        bits = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hexadecimal)
    }

    public func distance(to other: Self) -> Int { (bits ^ other.bits).nonzeroBitCount }

    public init?(luminance: [UInt8]) {
        let size = Self.sampleSize
        let frequencies = Self.frequencyCount
        guard luminance.count == size * size else { return nil }
        var rows = [Double](repeating: 0, count: size * frequencies)
        for row in 0..<size {
            for (index, weights) in Self.basis.enumerated() {
                var sum = 0.0
                for column in 0..<size {
                    sum += Double(luminance[row * size + column]) * weights[column]
                }
                rows[row * frequencies + index] = sum
            }
        }
        var coefficients: [Double] = []
        for weights in Self.basis {
            for index in 0..<frequencies {
                var sum = 0.0
                for row in 0..<size { sum += rows[row * frequencies + index] * weights[row] }
                coefficients.append(sum)
            }
        }
        let spatial = coefficients.dropFirst()
        let average = spatial.reduce(0, +) / Double(spatial.count)
        bits = spatial.reduce(UInt64(0)) { value, coefficient in
            (value << 1) | (coefficient > average + 1e-8 ? 1 : 0)
        }
    }
}

#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import ImageIO

public extension ImagePerceptualHash {
    init?(raster: CGImage) {
        let size = Self.sampleSize
        var samples = [UInt8](repeating: 255, count: size * size)
        let rendered = samples.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size,
                bitsPerComponent: 8, bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            let bounds = CGRect(x: 0, y: 0, width: size, height: size)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .medium
            context.draw(raster, in: bounds)
            return true
        }
        guard rendered else { return nil }
        self.init(luminance: samples)
    }

    /// A rule preview can be from an earlier build. Its embedded orientation still applies.
    init?(encodedPreview: Data) {
        guard let source = CGImageSourceCreateWithData(encodedPreview as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        self.init(raster: image)
    }
}
#endif
