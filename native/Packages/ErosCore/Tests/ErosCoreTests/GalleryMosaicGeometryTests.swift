import Foundation
import Testing
import ErosCore

struct GalleryMosaicGeometryTests {
    @Test func collectionPreferenceOnlyMapsAlternativeLayouts() {
        #expect(GalleryMosaicStyle(.list) == nil)
        #expect(GalleryMosaicStyle(.grid) == .grid)
        #expect(GalleryMosaicStyle(.waterfall) == .waterfall)
    }

    @Test func gridUsesRealColumnWidthAndExpandsToFitAccessibleTitles() {
        let plan = GalleryMosaicGeometry(width: 372, columns: 3, style: .grid, itemHeights: [190, 188, 265, 190])
        #expect(plan.frames == [
            CGRect(x: 0, y: 0, width: 120, height: 265),
            CGRect(x: 126, y: 0, width: 120, height: 265),
            CGRect(x: 252, y: 0, width: 120, height: 265),
            CGRect(x: 0, y: 271, width: 120, height: 216)
        ])
        #expect(plan.height == 487)
        let landscape = GalleryMosaicGeometry(width: 750, columns: 6, style: .grid, itemHeights: Array(repeating: 200, count: 6))
        #expect(landscape.frames.last == CGRect(x: 630, y: 0, width: 120, height: 216))
    }

    @Test func waterfallPlacesSourceOrderInTheShortestStableColumn() {
        let heights: [CGFloat] = [150, 70, 70, 110, 40, 35]
        let plan = GalleryMosaicGeometry(width: 368, columns: 3, style: .waterfall, itemHeights: heights)
        #expect(plan.frames == [
            CGRect(x: 0, y: 0, width: 120, height: 150),
            CGRect(x: 124, y: 0, width: 120, height: 70),
            CGRect(x: 248, y: 0, width: 120, height: 70),
            CGRect(x: 124, y: 74, width: 120, height: 110),
            CGRect(x: 248, y: 74, width: 120, height: 40),
            CGRect(x: 248, y: 118, width: 120, height: 35)
        ])
        #expect(plan.height == 184)
        let extended = GalleryMosaicGeometry(width: 368, columns: 3, style: .waterfall, itemHeights: heights + [70])
        #expect(Array(extended.frames.prefix(heights.count)) == plan.frames)
        #expect(extended.frames.last == CGRect(x: 0, y: 154, width: 120, height: 70))
    }

    @Test func imageFitPreservesAllEdgesForSquarePortraitLandscapeAndVeryTallCovers() throws {
        let slot = CGSize(width: 120, height: 160)
        let cases: [(Int, Int, CGSize)] = [
            (600, 600, CGSize(width: 120, height: 120)),
            (600, 800, slot),
            (800, 600, CGSize(width: 120, height: 90)),
            (20, 640, CGSize(width: 5, height: 160))
        ]
        for (width, height, expected) in cases {
            let image = try PixelSize(width: width, height: height)
            #expect(GalleryMosaicGeometry.fittedImageSize(image, within: slot) == expected)
        }
        #expect(GalleryMosaicGeometry.imageAspectRatio(nil) == 0.75)
        #expect(throws: AppError.invalidInput) { try PixelSize(width: 0, height: 800) }
    }

    @Test func unknownCoverSizeUsesTheEntirePlaceholderEvenOutsideTheDefaultRatio() {
        let landscape = CGSize(width: 160, height: 90)
        #expect(GalleryMosaicGeometry.coverSourceSize(nil, within: landscape) == landscape)
        #expect(GalleryMosaicGeometry.coverSourceSize(nil, within: .zero) == .zero)
        for style: GalleryMosaicStyle in [.grid, .waterfall] {
            #expect(GalleryMosaicGeometry.coverAspectRatio(nil, style: style, isTaggedWebtoon: false) == 0.75)
        }
    }

    @Test func coverSourceReusesTheLastMeasurementUntilANewBitmapArrives() throws {
        let slot = CGSize(width: 120, height: 160)
        let cached = try PixelSize(width: 800, height: 600)
        let current = try PixelSize(width: 300, height: 600)
        #expect(GalleryMosaicGeometry.coverSourceSize(nil, within: slot) == slot)
        #expect(GalleryMosaicGeometry.coverSourceSize(nil, knownSize: cached, within: slot)
            == CGSize(width: 120, height: 90))
        #expect(GalleryMosaicGeometry.coverSourceSize(current, knownSize: cached, within: slot)
            == CGSize(width: 80, height: 160))
        #expect(GalleryMosaicGeometry.coverSourceSize(current, within: slot) == CGSize(width: 80, height: 160))
        #expect(GalleryMosaicGeometry.coverSourceSize(nil, knownSize: cached, within: .zero) == .zero)
    }

    @Test func catalogLanguageUsesRecognizedCanonicalTagsAndSkipsModifiers() {
        #expect(GalleryLanguageBadge.code(for: [
            TagGroup(namespace: nil, tags: ["english"]),
            TagGroup(namespace: "artist", tags: ["german"]),
            TagGroup(namespace: "language", tags: ["translated", "rewrite", "speechless", "unknown", "chinese"])
        ]) == "ZH")
        #expect(GalleryLanguageBadge.code(for: [TagGroup(namespace: "language", tags: ["japanese"])]) == "JP")
        #expect(GalleryLanguageBadge.code(for: [TagGroup(namespace: nil, tags: ["english"])]) == "EN")
        #expect(GalleryLanguageBadge.code(for: [
            TagGroup(namespace: "artist", tags: ["english"]),
            TagGroup(namespace: "language", tags: ["translated", "speechless", "unknown"])
        ]) == nil)
        #expect(GalleryLanguageBadge.code(for: []) == nil)
    }

    @Test func taggedWebtoonKeepsThePlaceholderRatioAfterItsSizeIsKnown() throws {
        let cover = try PixelSize(width: 400, height: 640)
        for style: GalleryMosaicStyle in [.grid, .waterfall] {
            #expect(GalleryMosaicGeometry.coverAspectRatio(nil, style: style, isTaggedWebtoon: true) == 0.75)
            #expect(GalleryMosaicGeometry.coverAspectRatio(cover, style: style, isTaggedWebtoon: true) == 0.75)
        }
        #expect(GalleryMosaicGeometry.usesWebtoonCoverSlot(cover, isTaggedWebtoon: true))
        #expect(!GalleryMosaicGeometry.usesWebtoonCoverSlot(cover, isTaggedWebtoon: false))
        #expect(GalleryMosaicGeometry.coverAspectRatio(cover, style: .waterfall, isTaggedWebtoon: false) == 0.625)
    }

    @Test func veryTallCoverWithoutTagKeepsItsEdgesWithinTheFixedSlot() throws {
        let cover = try PixelSize(width: 20, height: 640)
        #expect(!GalleryMosaicGeometry.usesWebtoonCoverSlot(nil, isTaggedWebtoon: false))
        #expect(GalleryMosaicGeometry.usesWebtoonCoverSlot(cover, isTaggedWebtoon: false))
        let ratio = GalleryMosaicGeometry.coverAspectRatio(cover, style: .waterfall, isTaggedWebtoon: false)
        #expect(ratio == 0.75)
        let slot = CGSize(width: 120, height: 120 / ratio)
        #expect(slot.height == 160)
        #expect(GalleryMosaicGeometry.fittedImageSize(cover, within: slot) == CGSize(width: 5, height: 160))
    }
}
