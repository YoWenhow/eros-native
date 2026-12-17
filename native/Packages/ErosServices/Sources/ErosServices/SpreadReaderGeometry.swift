import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Shared-height, edge-to-edge images. Only outside the fitted group may letterbox.
public struct SpreadReaderGeometry: Sendable {
    public let frames: [CGRect]
    private let viewport: CGSize
    public init(width: Double, height: Double, aspectRatios: [Double]) {
        viewport = CGSize(width: width, height: height)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              (1...2).contains(aspectRatios.count) else { frames = []; return }
        let ratios = aspectRatios.map { $0.isFinite && $0 > 0 ? min(100_000, max(0.00001, $0)) : 2.0 / 3.0 }
        let sum = ratios.reduce(0, +)
        let fittedHeight = min(height, width / sum)
        var x = (width - fittedHeight * sum) / 2
        let y = (height - fittedHeight) / 2
        frames = ratios.map { ratio in
            let frame = CGRect(x: x, y: y, width: fittedHeight * ratio, height: fittedHeight)
            x += Double(frame.width)
            return frame
        }
    }

    /// Columns are in physical display order, including right-to-left spreads.
    /// Use outer letterboxing first. Never put a control over its peer.
    public func displayFrames(blockedColumns: IndexSet) -> [CGRect] {
        guard !frames.isEmpty, frames.indices.contains(where: blockedColumns.contains) else { return frames }
        let minimumWidth = min(220, viewport.width / CGFloat(frames.count))
        let minimumHeight = min(240, viewport.height)
        var result = frames
        let left = blockedColumns.contains(0)
        let right = frames.count == 2 && blockedColumns.contains(1)
        if frames.count == 1 {
            result[0].size.width = max(frames[0].width, minimumWidth)
            result[0].origin.x = (viewport.width - result[0].width) / 2
        } else {
            let seam = frames[0].maxX
            let split = min(max(seam, left ? minimumWidth : 0),
                            viewport.width - (right ? minimumWidth : 0))
            // Only a spread with insufficient outer space needs a different split.
            // The peer keeps its original frame whenever the margin suffices.
            if left || split != seam {
                let start = left ? min(frames[0].minX, split - minimumWidth) : frames[0].minX
                result[0].origin.x = max(0, start)
                result[0].size.width = split - result[0].minX
            }
            if right || split != seam {
                let end = right ? max(frames[1].maxX, split + minimumWidth) : frames[1].maxX
                result[1].origin.x = split
                result[1].size.width = min(viewport.width, end) - split
            }
        }
        for i in result.indices where blockedColumns.contains(i) && result[i].height < minimumHeight {
            result[i].size.height = minimumHeight
            result[i].origin.y = (viewport.height - minimumHeight) / 2
        }
        return result
    }
}
