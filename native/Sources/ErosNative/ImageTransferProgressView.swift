import SwiftUI
import ErosCore
import ErosServices

struct ImageTransferProgressView: View {
    let owner: TransferOwner
    let loadStartedAt: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pageNumber: String {
        if case .reader(_, _, let page) = owner { return String(page.displayNumber) }
        return ""
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let progress = TransferProgress.shared.snapshot(owner: owner, finishedSince: loadStartedAt)
            let fraction = progress.received > 0 && !progress.isEstimated ? progress.fraction : nil
            // Only the track participates in layout. Neither label may move
            // its midpoint when the page number or percentage changes width.
            ReaderLoadingTrack(fraction: fraction, reduceMotion: reduceMotion)
                .frame(width: 180, height: 4)
                .overlay(alignment: .top) {
                    Text(pageNumber).font(.caption).monospacedDigit()
                        .fixedSize()
                        .alignmentGuide(.top) { $0[.top] - 12 }
                }
                .overlay(alignment: .trailing) {
                    if let fraction {
                        Text("\(Int(fraction * 100))%")
                            .font(.caption).monospacedDigit().fixedSize()
                            .padding(.leading, 8)
                            .frame(width: 0, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("第 " + pageNumber + " 页加载")
            .accessibilityValue(fraction.map { "\(Int($0 * 100))%" } ?? "正在加载")
        }
        .allowsHitTesting(false)
    }
}

private struct ReaderLoadingTrack: View {
    let fraction: Double?
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.15))
                if let fraction {
                    Capsule().fill(.tint)
                        .frame(width: geometry.size.width * min(1, max(0, fraction)))
                } else if reduceMotion {
                    Capsule().fill(.tint)
                        .frame(width: geometry.size.width * 0.3)
                        .offset(x: geometry.size.width * 0.35)
                } else {
                    ReaderLoadingSweep()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .clipShape(Capsule())
        }
        .environment(\.layoutDirection, .leftToRight)
        .appAccentTint()
    }
}

@MainActor final class ReaderTransferOverlay:UIView {
    private let content:UIView
    convenience init?(loader: ReaderViewModel, index: Int, loadStartedAt: TimeInterval) {
        guard let page = try? PageIndex(index) else { return nil }
        self.init(owner: .reader(loader.document.scope, loader.document.reference.key.galleryID, page),
                  loadStartedAt: loadStartedAt)
    }

    func place(in bounds: CGRect, viewport: CGRect? = nil) {
        frame = VerticalReaderGeometry.transferFrame(in: bounds, viewport: viewport)
    }

    init(owner: TransferOwner, loadStartedAt: TimeInterval) {
        let accent = PreferencesStore.shared.value.appAccent
        content = UIHostingConfiguration {
            ImageTransferProgressView(owner: owner, loadStartedAt: loadStartedAt)
                .environment(\.appAccent, accent)
        }.margins(.all, 0).makeContentView()
        super.init(frame:.zero)
        isUserInteractionEnabled=false;backgroundColor = .clear
        content.backgroundColor = .clear;addSubview(content)
    }
    required init?(coder:NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews();content.frame=bounds }
}
