import XCTest
import ErosServices

final class VerticalReaderTests: XCTestCase {
    func testLateDimensionsAndRotationPreservePageFraction() {
        let old = VerticalReaderGeometry(count: 1000, width: 400)
        let location = old.anchor(at: old.offset(index: 37, fraction: 0.4))
        let updated = VerticalReaderGeometry(count: 1000, width: 800, ratios: [0: 8, 35: 0.5, 37: 12])
        let restored = updated.anchor(at: updated.offset(index: location.index, fraction: location.fraction))
        XCTAssertEqual(restored.index, 37)
        XCTAssertEqual(restored.fraction, 0.4, accuracy: 0.0001)
        XCTAssertNotEqual(updated.offset(index: 37), old.offset(index: 37))
    }
    func testRapidJumpsRetainAtMostFivePagesWithoutAccumulation() {
        let layout = VerticalReaderGeometry(count: 10000, width: 400)
        for index in [0, 9999, 20, 4500, 1] {
            let pages = layout.retained(around: index)
            XCTAssertLessThanOrEqual(pages.count, 5)
            XCTAssertTrue(pages.contains(index))
            XCTAssertTrue(pages.allSatisfy { abs($0 - index) <= 2 && $0 >= 0 && $0 < 10000 })
        }
    }
    func testEmptyBoundsAndMixedAspectRatios() {
        let empty = VerticalReaderGeometry(count: 0, width: 0)
        XCTAssertNil(empty.visible(from: 0, to: 100)); XCTAssertTrue(empty.retained(around: 0).isEmpty)
        let layout = VerticalReaderGeometry(count: 4, width: 400, ratios: [0: 0.1, 1: 10, 2: .nan, 3: -1])
        XCTAssertEqual(layout.heights, [120, 4000, 600, 600])
        XCTAssertEqual(layout.anchor(at: -200).index, 0)
        XCTAssertEqual(layout.anchor(at: 999999).index, 3)
        XCTAssertEqual(layout.anchor(at: 999999).fraction, 1)
        XCTAssertEqual(layout.visible(from: 128, to: 3000), 1...1)
    }

    func testLongPageProgressStaysInsideUnobscuredViewport() {
        let tile = CGRect(x: 0, y: 0, width: 440, height: 9841.4)
        let centered = VerticalReaderGeometry.transferFrame(in: tile)
        for top: CGFloat in [-180, 100, 4530, 8800, 9620] {
            let viewport = CGRect(x: 0, y: top, width: 440, height: 700)
            let frame = VerticalReaderGeometry.transferFrame(in: tile, viewport: viewport)
            XCTAssertTrue(tile.contains(frame))
            XCTAssertTrue(viewport.contains(frame))
            XCTAssertEqual(frame.size, centered.size)
            if viewport.contains(centered) { XCTAssertEqual(frame, centered) }
        }
    }

    func testProgressKeepsNormalCenterAndHandlesPartialPage() {
        let tile = CGRect(x: 0, y: 0, width: 440, height: 660)
        let normal = CGRect(x: 12, y: 285, width: 416, height: 90)
        XCTAssertEqual(VerticalReaderGeometry.transferFrame(in: tile), normal)
        XCTAssertEqual(VerticalReaderGeometry.transferFrame(in: tile, viewport: tile), normal)
        let other = tile.offsetBy(dx: 0, dy: 690)
        XCTAssertEqual(VerticalReaderGeometry.transferFrame(in: tile, viewport: other), normal)
        let sliver = tile.offsetBy(dx: 0, dy: 630)
        let partial = VerticalReaderGeometry.transferFrame(in: tile, viewport: sliver)
        XCTAssertTrue(tile.contains(partial))
        XCTAssertTrue(partial.intersects(sliver))
    }
}
