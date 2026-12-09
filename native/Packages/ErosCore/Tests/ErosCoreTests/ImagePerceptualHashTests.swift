import Foundation
import Testing
import ErosCore

struct ImagePerceptualHashTests {
    @Test func quantizationAndBrightnessKeepTheSameImageWithinTheThreshold() throws {
        let original = (0..<(32 * 32)).map { index -> UInt8 in
            let x = index % 32
            let y = index / 32
            return UInt8(24 + ((x * 13 + y * 7) ^ (x * y)) % 180)
        }
        let recompressed = original.map { UInt8((Int($0) / 4) * 4 + 12) }
        let reflected = stride(from: 0, to: original.count, by: 32).flatMap { offset in
            original[offset..<offset + 32].reversed()
        }
        let anchor = try #require(ImagePerceptualHash(luminance: original))
        let similar = try #require(ImagePerceptualHash(luminance: recompressed))
        let different = try #require(ImagePerceptualHash(luminance: reflected))
        #expect(anchor.distance(to: similar) <= ImagePerceptualHash.distanceThreshold)
        #expect(anchor.distance(to: different) > ImagePerceptualHash.distanceThreshold)
    }

    @Test func perceptualHashesRoundTripAsFixedWidthHex() throws {
        let hash = ImagePerceptualHash(bits: 0xFEDCBA9876543210)
        let roundTrip = try JSONDecoder().decode(ImagePerceptualHash.self, from: JSONEncoder().encode(hash))
        #expect(roundTrip == hash)
        #expect(roundTrip.hexadecimal == "fedcba9876543210")
        let white = try #require(ImagePerceptualHash(luminance: Array(repeating: 255, count: 1024)))
        #expect(white.bits == 0)
    }
}
