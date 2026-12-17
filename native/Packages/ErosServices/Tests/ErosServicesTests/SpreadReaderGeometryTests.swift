import XCTest
import ErosServices

final class SpreadReaderGeometryTests: XCTestCase {
    func testPortraitPairUsesFullHeightAndTouchesAtCenter() {
        let frames = SpreadReaderGeometry(width: 900, height: 400, aspectRatios: [0.7, 0.7]).frames
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].height, 400); XCTAssertEqual(frames[0].minY, 0)
        XCTAssertEqual(frames[0].maxX, frames[1].minX, accuracy: 0.000001)
        XCTAssertEqual(frames[0].maxX, 450, accuracy: 0.000001)
    }
    func testMixedRatiosFitBothWithoutGutterCroppingOrDistortion() {
        for ratios in [[0.6, 1.8], [1.8, 0.6], [0.1, 10.0]] {
            for size in [(900.0,400.0), (400.0,900.0)] {
                let f = SpreadReaderGeometry(width: size.0, height: size.1, aspectRatios: ratios).frames
                XCTAssertEqual(f[0].maxX, f[1].minX, accuracy: 0.000001)
                XCTAssertEqual(f[0].height, f[1].height)
                for (i, rect) in f.enumerated() {
                    XCTAssertGreaterThanOrEqual(rect.minX, -0.000001); XCTAssertLessThanOrEqual(rect.maxX, size.0 + 0.000001)
                    XCTAssertGreaterThanOrEqual(rect.minY, 0); XCTAssertLessThanOrEqual(rect.maxY, size.1 + 0.000001)
                    XCTAssertEqual(rect.width / rect.height, ratios[i], accuracy: 0.000001)
                }
            }
        }
    }
    func testCoverAndInvalidViewportDoNotInventSecondPage() {
        XCTAssertEqual(SpreadReaderGeometry(width: 900, height: 400, aspectRatios: [0.7]).frames.count, 1)
        for size in [(0.0,400.0), (-1.0,400.0), (Double.infinity,400.0), (900.0,Double.nan)] {
            XCTAssertTrue(SpreadReaderGeometry(width: size.0, height: size.1, aspectRatios: [0.7,0.7]).frames.isEmpty)
        }
        XCTAssertTrue(SpreadReaderGeometry(width: 900, height: 400, aspectRatios: []).frames.isEmpty)
    }
    func testUnknownAndLateDimensionsRemainFiniteAndAdjacent() {
        for ratios in [[Double.nan, -1], [Double.infinity, 0], [Double.greatestFiniteMagnitude, Double.leastNonzeroMagnitude], [0.6,0.9]] {
            let f = SpreadReaderGeometry(width: 900, height: 400, aspectRatios: ratios).frames
            XCTAssertEqual(f[0].maxX, f[1].minX, accuracy: 0.000001)
            XCTAssertTrue(f.allSatisfy { $0.width.isFinite && $0.height.isFinite && $0.width > 0 && $0.height > 0 })
        }
    }

    func testBlockedLongPageUsesOuterSpaceWithoutMovingPeer() {
        let geometry = SpreadReaderGeometry(width: 956, height: 440, aspectRatios: [0.05, 0.04854])
        let original = geometry.frames
        XCTAssertEqual(original[0].width, 22)
        for i in original.indices {
            let shown = geometry.displayFrames(blockedColumns: [i])
            XCTAssertEqual(shown[i].width, 220, accuracy: 0.000001)
            XCTAssertEqual(shown[1 - i], original[1 - i])
            XCTAssertEqual(shown[0].maxX, shown[1].minX, accuracy: 0.000001)
        }
        XCTAssertEqual(geometry.displayFrames(blockedColumns: []), original)
        XCTAssertEqual(geometry.displayFrames(blockedColumns: [2]), original)
    }

    func testBlockedSpreadsFitViewportEvenWithExtremeRatios() {
        let bounds = CGRect(x: 0, y: 0, width: 672, height: 320)
        for ratios in [[0.02, 2.6], [2.6, 0.02], [0.02, 0.01], [7.0, 8.0]] {
            let geometry = SpreadReaderGeometry(width: 672, height: 320, aspectRatios: ratios)
            for blocked: IndexSet in [[0], [1], [0, 1]] {
                let frames = geometry.displayFrames(blockedColumns: blocked)
                XCTAssertEqual(frames[0].maxX, frames[1].minX, accuracy: 0.000001)
                for i in frames.indices {
                    XCTAssertGreaterThan(frames[i].width, 0)
                    XCTAssertGreaterThanOrEqual(frames[i].minX, -0.000001)
                    XCTAssertLessThanOrEqual(frames[i].maxX, bounds.maxX + 0.000001)
                    if blocked.contains(i) {
                        XCTAssertGreaterThanOrEqual(frames[i].width, 220 - 0.000001)
                        XCTAssertGreaterThanOrEqual(frames[i].height, 240)
                    }
                }
            }
        }
    }

    func testBlockedSingletonAndOrdinarySpread() {
        let single = SpreadReaderGeometry(width: 956, height: 440, aspectRatios: [0.05])
        let rect = single.displayFrames(blockedColumns: [0])[0]
        XCTAssertEqual(rect.midX, 478)
        XCTAssertEqual(rect.width, 220)
        let normal = SpreadReaderGeometry(width: 956, height: 440, aspectRatios: [0.75, 0.75])
        XCTAssertEqual(normal.displayFrames(blockedColumns: [0, 1]), normal.frames)
        XCTAssertTrue(SpreadReaderGeometry(width: 0, height: 440, aspectRatios: [1])
            .displayFrames(blockedColumns: [0]).isEmpty)
    }
}
