import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum GalleryMosaicStyle: Equatable, Sendable {
    case grid
    case waterfall

    public init?(_ layout: GalleryListLayout) {
        switch layout {
        case .list: return nil
        case .grid: self = .grid
        case .waterfall: self = .waterfall
        }
    }

    public var spacing: CGFloat { self == .grid ? 6 : 4 }
}

/// A plan indexed by source order, independent of the image decode and scroll lifetimes.
public struct GalleryMosaicGeometry: Equatable, Sendable {
    public static let placeholderAspectRatio: CGFloat = 3.0 / 4.0

    public let frames: [CGRect]
    public let height: CGFloat

    public static func columnWidth(in width: CGFloat, columns: Int, style: GalleryMosaicStyle) -> CGFloat {
        guard width.isFinite, width > 0, columns > 0 else { return 0 }
        return max(0, (width - CGFloat(columns - 1) * style.spacing) / CGFloat(columns))
    }

    public init(width: CGFloat, columns: Int, style: GalleryMosaicStyle, itemHeights: [CGFloat]) {
        let columnWidth = Self.columnWidth(in: width, columns: columns, style: style)
        guard columnWidth > 0, !itemHeights.isEmpty else {
            frames = []
            height = 0
            return
        }

        let step = columnWidth + style.spacing
        let heights = itemHeights.map { $0.isFinite ? max(0, $0) : 0 }
        var placements: [CGRect] = []
        placements.reserveCapacity(heights.count)
        switch style {
        case .grid:
            var y: CGFloat = 0
            for start in stride(from: 0, to: heights.count, by: columns) {
                let end = min(start + columns, heights.count)
                let rowHeight = max(columnWidth * 1.8, heights[start..<end].max() ?? 0)
                for index in start..<end {
                    placements.append(CGRect(x: CGFloat(index - start) * step, y: y,
                                             width: columnWidth, height: rowHeight))
                }
                y += rowHeight + style.spacing
            }
            height = y - style.spacing
        case .waterfall:
            var nextY = Array(repeating: CGFloat.zero, count: columns)
            for itemHeight in heights {
                // Use the first shortest column to resolve ties in source order.
                let column = nextY.indices.min { nextY[$0] < nextY[$1] } ?? 0
                placements.append(CGRect(x: CGFloat(column) * step, y: nextY[column],
                                         width: columnWidth, height: itemHeight))
                nextY[column] += itemHeight + style.spacing
            }
            height = (nextY.max() ?? style.spacing) - style.spacing
        }
        frames = placements
    }

    public static func imageAspectRatio(_ image: PixelSize?) -> CGFloat {
        guard let image else { return placeholderAspectRatio }
        return CGFloat(image.width) / CGFloat(image.height)
    }

    /// Keep the zoom source in the full slot until a bitmap size has been measured.
    public static func coverSourceSize(
        _ pixelSize: PixelSize?, knownSize: PixelSize? = nil, within bounds: CGSize
    ) -> CGSize {
        guard let size = pixelSize ?? knownSize else { return bounds }
        return fittedImageSize(size, within: bounds)
    }

    public static func fittedImageSize(_ image: PixelSize, within bounds: CGSize) -> CGSize {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0
        else { return .zero }
        let aspect = imageAspectRatio(image)
        if bounds.width / bounds.height > aspect {
            return CGSize(width: bounds.height * aspect, height: bounds.height)
        }
        return CGSize(width: bounds.width, height: bounds.width / aspect)
    }

    public static func usesWebtoonCoverSlot(_ image: PixelSize?, isTaggedWebtoon: Bool) -> Bool {
        // Collection responses can omit the canonical tag. Use the decoded
        // aspect ratio to recognize exceptionally tall covers in that case.
        isTaggedWebtoon || imageAspectRatio(image) < 0.5
    }

    public static func coverAspectRatio(
        _ image: PixelSize?, style: GalleryMosaicStyle, isTaggedWebtoon: Bool
    ) -> CGFloat {
        if style == .grid || usesWebtoonCoverSlot(image, isTaggedWebtoon: isTaggedWebtoon) {
            return placeholderAspectRatio
        }
        return imageAspectRatio(image)
    }
}

public enum GalleryLanguageBadge {
    /// Canonical names and abbreviations used by the original compact and grid views.
    private static let codes = [
        "chinese": "ZH", "japanese": "JP", "english": "EN", "dutch": "NL", "french": "FR",
        "german": "DE", "hungarian": "HU", "italian": "IT", "korean": "KR", "polish": "PL",
        "portuguese": "PT", "russian": "RU", "spanish": "ES", "thai": "TH", "vietnamese": "VI"
    ]

    public static func code(for groups: [TagGroup]) -> String? {
        for namespace: String? in ["language", nil] {
            for group in groups where group.namespace == namespace {
                for tag in group.tags {
                    if let code = codes[tag] { return code }
                }
            }
        }
        return nil
    }
}
