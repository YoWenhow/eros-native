import SwiftUI
import UIKit
import ErosCore
import ErosServices

@MainActor final class ImageBlockCatalog: ObservableObject {
    static let shared = ImageBlockCatalog()
    @Published private(set) var revision = 0
    @Published private(set) var previewRevision = 0
    func changed() { revision &+= 1; previewChanged() }
    func previewChanged() { previewRevision &+= 1 }
}

enum PageThumbnailImageRules: Sendable {
    case loading
    case ready(ImageBlockMatcher)
}

private struct PageThumbnailImageRulesKey: EnvironmentKey {
    static let defaultValue: PageThumbnailImageRules? = nil
}

extension EnvironmentValues {
    var pageThumbnailImageRules: PageThumbnailImageRules? {
        get { self[PageThumbnailImageRulesKey.self] }
        set { self[PageThumbnailImageRulesKey.self] = newValue }
    }
}

extension View {
    func matchImageBlockThumbnails(scope: SessionScope,
        load: @escaping @MainActor () async throws -> ImageBlockMatcher) -> some View {
        modifier(PageThumbnailImageRulesModifier(scope: scope, load: load))
    }
}

private struct PageThumbnailImageRulesModifier: ViewModifier {
    let scope: SessionScope
    let load: @MainActor () async throws -> ImageBlockMatcher
    @ObservedObject private var catalog = ImageBlockCatalog.shared
    @State private var snapshot: Snapshot?

    private struct Request: Equatable {
        let scope: SessionScope
        let revision: Int
    }
    private struct Snapshot {
        let scope: SessionScope
        let matcher: ImageBlockMatcher
    }

    func body(content: Content) -> some View {
        let request = Request(scope: scope, revision: catalog.previewRevision)
        // Keep showing the last result for this session while a changed rule set is read.
        let rules = snapshot.flatMap { $0.scope == request.scope ? $0.matcher : nil }
        content
            .environment(\.pageThumbnailImageRules, rules.map(PageThumbnailImageRules.ready) ?? .loading)
            .task(id: request) {
                guard let matcher = try? await load(),
                      !Task.isCancelled, catalog.previewRevision == request.revision else { return }
                snapshot = Snapshot(scope: request.scope, matcher: matcher)
            }
    }
}

@MainActor final class ThumbnailImageBlockActions: ObservableObject {
    static let shared = ThumbnailImageBlockActions()

    struct Feedback: Identifiable {
        let id = UUID()
        let text: String
        let symbol: String
    }

    @Published private(set) var feedback: Feedback?
    private let jobs = ThumbnailImageBlockJobs()

    func use(_ scope: SessionScope?) {
        if jobs.use(scope) { feedback = nil }
    }

    func submit(_ page: ReaderPage, summary: GallerySummary?, reader: ReaderViewModel,
                thumbnail: PreviewBitmapKey, previews: PreviewImageLoader) {
        let document = reader.document
        let key = ReaderPageKey(gallery: document.reference.key, index: page.index)
        let cached = PreviewBitmaps.shared.memory.entry(for: thumbnail).value

        jobs.submit(key, scope: document.scope) {
            _ = try await reader.blockPageImage(page, summary: summary, prepareThumbnail: {
                let bitmap: UIImage
                if let cached {
                    bitmap = cached
                } else {
                    let raster = try await PreviewRasterDecoder.shared.image(for: thumbnail, loader: previews)
                    bitmap = UIImage(cgImage: raster)
                }
                guard let hash = await ReaderImageDecoder.perceptualHash(bitmap) else { return nil }
                return (hash, try await ReaderImageDecoder.imageBlockPreview(bitmap))
            }) { bytes in
                let bitmap = try await ReaderImageDecoder.thumbnail(bytes)
                let hash = await ReaderImageDecoder.perceptualHash(bitmap)
                let preview = try? await ReaderImageDecoder.imageBlockPreview(bitmap)
                return (hash, preview)
            }
        } completion: { [weak self] outcome in
            let pageNumber = page.index.displayNumber
            let receipt: Feedback
            switch outcome {
            case .added:
                ImageBlockCatalog.shared.changed()
                receipt = Feedback(text: "第 \(pageNumber) 页已加入图像屏蔽", symbol: "checkmark.circle")
            case .failed:
                receipt = Feedback(text: "第 \(pageNumber) 页屏蔽失败，请重试", symbol: "exclamationmark.circle")
            }
            self?.feedback = receipt
            UIAccessibility.post(notification: .announcement, argument: receipt.text)
        }
    }

    func dismiss(_ id: UUID) {
        if feedback?.id == id { feedback = nil }
    }
}

struct ThumbnailImageBlockFeedback: View {
    @ObservedObject private var actions = ThumbnailImageBlockActions.shared

    var body: some View {
        if let feedback = actions.feedback {
            Label(feedback.text, systemImage: feedback.symbol)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .accessibilityHidden(true)
                .task(id: feedback.id) {
                    do { try await Task.sleep(for: .seconds(3)) }
                    catch { return }
                    actions.dismiss(feedback.id)
                }
        }
    }
}

struct ImageBlockedPageView: View {
    let loader: ReaderViewModel
    let memory: ReaderImageMemory
    let onReveal: () -> Void
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        VStack(spacing: 12) {
            Text("已屏蔽").font(.headline)
            Text(loader.blockedImage?.perceptualHash != nil ? "相似图片 pHash 匹配" : "相同文件 SHA-256 精确匹配")
                .font(.caption).foregroundStyle(.secondary)
            if let note = loader.blockedImage?.note { Text(note).font(.footnote).lineLimit(3) }
            Button("本次显示") {
                if let digest = loader.contentDigest { memory.reveal(digest); onReveal() }
            }.disabled(busy)
            Button("删除规则") {
                busy = true
                Task {
                    defer { busy = false }
                    do { try await loader.removeCurrentImageBlock(); ImageBlockCatalog.shared.changed() }
                    catch { self.error = "规则删除失败，请重试。" }
                }
            }.disabled(busy)
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
    }
}

@MainActor final class ReaderImageBlockOverlay: UIView {
    private let content: UIView
    private var controlRegion: CGRect?
    func setControlRegion(_ region: CGRect) { controlRegion = region; setNeedsLayout() }
    init(loader: ReaderViewModel, memory: ReaderImageMemory, onReveal: @escaping () -> Void) {
        content = UIHostingConfiguration {
            ImageBlockedPageView(loader: loader, memory: memory, onReveal: onReveal)
        }.margins(.all, 0).makeContentView()
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() { super.layoutSubviews(); content.frame = controlRegion ?? bounds }
}

struct ImageBlockSettingsView: View {
    let owner: AccountID
    let service: ImageBlockService
    @ObservedObject private var catalog = ImageBlockCatalog.shared
    @ObservedObject private var privacy = PrivacyController.shared
    @State private var entries: [BlockImageEntry] = []
    @State private var selectedPreview: BlockImageEntry?
    @State private var error: String?
    @State private var deleting: BlockImageEntry?
    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.red).background(NativeMainScrollAnchor())
                Button {
                    Task { await load() }
                } label: {
                    Text("重试").appAccentForeground()
                }
            }
            ForEach(entries) { entry in
                Button { selectedPreview = entry } label: {
                    HStack(spacing: 12) {
                        ImageBlockThumbnail(entry: entry, service: service,
                                            revision: privacy.locked || privacy.profileTransitioning ? nil : catalog.previewRevision)
                        VStack(alignment: .leading, spacing: 5) {
                            if let note = entry.note { Text(note) }
                            Text(entry.perceptualHash != nil ? "感知哈希 pHash" : "SHA-256 v\(entry.algorithmVersion)").font(.caption)
                            Text(entry.perceptualHash?.hexadecimal ?? entry.digest)
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(NativeMainScrollAnchor())
                .accessibilityHint("打开图像预览")
                .swipeActions { Button("删除", role: .destructive) { deleting = entry } }
            }
            if entries.isEmpty && error == nil {
                Text("暂无图像屏蔽规则").foregroundStyle(.secondary).background(NativeMainScrollAnchor())
            }
        }.navigationTitle("图像屏蔽").navigationBarTitleDisplayMode(.inline)
            .task(id: "\(owner.value)-\(catalog.revision)") { await load() }
            .refreshable { await load() }
            .sheet(item: $selectedPreview) { entry in
                ImageBlockPreviewSheet(entry: entry, service: service)
            }
            .onChange(of: privacy.locked || privacy.profileTransitioning) { _, restricted in
                if restricted { selectedPreview = nil }
            }
            .alert("删除图像屏蔽规则？", item: $deleting) { entry in
                Button("删除规则", role: .destructive) {
                    Task {
                        do { try await service.remove(entry, owner: owner); catalog.changed() }
                        catch { self.error = "规则删除失败，请重试。" }
                    }
                }
                Button("取消", role: .cancel) {}
            }
        .nativeTabPage()
    }
    private func load() async {
        do {
            let values = try await service.entries(owner: owner)
            try Task.checkCancellation()
            entries = values; error = nil
        } catch is CancellationError {} catch { self.error = "图像规则读取失败，请重试。" }
    }
}

private struct ImageBlockThumbnail: View {
    let entry: BlockImageEntry
    let service: ImageBlockService
    let revision: Int?
    @State private var image: UIImage?

    var body: some View {
        Group {
            if revision != nil, let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .frame(width: 52, height: 64)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6))
        .clipShape(.rect(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: revision) {
            guard revision != nil else { image = nil; return }
            let result: UIImage?
            do {
                if let data = try await service.preview(entry, owner: entry.owner) {
                    result = try await ReaderImageDecoder.thumbnail(data)
                } else {
                    result = nil
                }
            } catch { result = nil }
            if !Task.isCancelled { image = result }
        }
    }
}

private struct ImageBlockPreviewSheet: View {
    let entry: BlockImageEntry
    let service: ImageBlockService
    @Environment(\.dismiss) private var dismiss
    @State private var state: PreviewState = .loading

    private enum PreviewState {
        case loading
        case image(UIImage)
        case unavailable
        case failed
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Group {
                    switch state {
                    case .loading:
                        ProgressView("正在读取预览…")
                    case .image(let image):
                        ImageBlockZoomView(image: image)
                            .accessibilityLabel("被屏蔽的图片")
                    case .unavailable:
                        ContentUnavailableView("暂无预览", systemImage: "photo")
                    case .failed:
                        ContentUnavailableView("预览读取失败", systemImage: "exclamationmark.circle")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Text(entry.perceptualHash?.hexadecimal ?? entry.digest)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 10)
            }
            .navigationTitle("图像预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .task { await load() }
        }
    }

    private func load() async {
        do {
            guard let data = try await service.preview(entry, owner: entry.owner) else {
                if !Task.isCancelled { state = .unavailable }
                return
            }
            let image = try await ReaderImageDecoder.decode(data, continuous: false)
            try Task.checkCancellation()
            state = .image(image)
        } catch {
            if !Task.isCancelled { state = .failed }
        }
    }
}

private struct ImageBlockZoomView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ReaderZoomScrollView {
        let scroll = ReaderZoomScrollView()
        scroll.delegate = context.coordinator
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.addSubview(scroll.picture)
        return scroll
    }

    func updateUIView(_ scroll: ReaderZoomScrollView, context: Context) {
        if scroll.picture.image !== image {
            scroll.display(image, pageID: 0, rightToLeft: false, animate: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ReaderZoomScrollView)?.picture
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ReaderZoomScrollView)?.centerPicture()
        }
    }
}
