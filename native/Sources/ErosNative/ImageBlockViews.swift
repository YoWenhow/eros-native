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

struct ImageBlockedPageView: View {
    let loader: ReaderViewModel
    let memory: ReaderImageMemory
    let onReveal: () -> Void
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        VStack(spacing: 12) {
            Text("已屏蔽").font(.headline)
            Text("相同文件 SHA-256 精确匹配").font(.caption).foregroundStyle(.secondary)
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
                            Text("SHA-256 v\(entry.algorithmVersion)").font(.caption)
                            Text(entry.digest).font(.caption.monospaced()).foregroundStyle(.secondary)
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
                Text("暂无精确图像屏蔽规则").foregroundStyle(.secondary).background(NativeMainScrollAnchor())
            }
        }.navigationTitle("精确图像屏蔽").navigationBarTitleDisplayMode(.inline)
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
                Text(entry.digest)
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
