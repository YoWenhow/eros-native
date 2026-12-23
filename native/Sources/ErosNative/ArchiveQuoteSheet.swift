import SwiftUI
import UIKit
import ErosCore
import ErosServices

struct ArchiveQuoteSheet: View {
    let services: AppContainer
    let request: GalleryRequest
    let summary: GallerySummary
    let metadata: DownloadLibraryMetadata
    let galleryInfo: DownloadGalleryInfo?
    @Environment(\.dismiss) private var dismiss
    @State private var cards = ArchiveQuoteCards()
    private var offers: [ArchiveOffer] { cards.offers }
    @State private var operations:[DownloadVariant:ArchiveOperation]=[:]
    @State private var local = ArchiveDownloadStatus()
    @State private var loading=true
    @State private var busy=false
    @State private var message:String?
    @State private var reload: UUID?
    @State private var handledRefresh: UUID?
    @State private var confirmation: Confirmation?
    @State private var destination: DownloadDestinationModel
    private var blocked: Bool { busy || destination.busy }

    init(services: AppContainer, request: GalleryRequest, summary: GallerySummary,
         metadata: DownloadLibraryMetadata, galleryInfo: DownloadGalleryInfo?) {
        self.services = services
        self.request = request
        self.summary = summary
        self.metadata = metadata
        self.galleryInfo = galleryInfo
        // Folder-only mode. Archive identity and offers remain owned by this sheet.
        _destination = State(initialValue: DownloadDestinationModel(store: services.database,
            sessions: services.sessions, scope: request.scope, folderPreferences: .shared))
    }

    private enum Confirmation {
        case create(ArchiveOffer, ArchiveOperation?)
        case stopWaiting(DownloadVariant)

        var title: String {
            switch self {
            case .create(let offer, _):
                offer.variant == .original ? "创建原始档案？" : "创建重采样档案？"
            case .stopWaiting:
                "停止本地等待？"
            }
        }
    }

    var body:some View {
        NavigationStack {
            List {
                if loading { ProgressView().frame(maxWidth:.infinity).listRowBackground(Color.clear) }
                if let message { Text(message).foregroundStyle(.secondary) }
                let variants = [DownloadVariant.original, .display].filter { variant in
                    offers.contains { $0.variant == variant } || operations[variant] != nil ||
                        cards.interrupted.contains(variant)
                }
                if !variants.isEmpty {
                    HStack(spacing: ArchiveQuoteRowMask.gap) {
                        ForEach(variants, id: \.self) { variant in
                            archiveCard(variant, offer: offers.first { $0.variant == variant })
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .buttonStyle(.borderless)
                    .background { ArchiveQuoteRowMask(split: variants.count == 2) }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                }
                if services.archiveOperations == nil && !offers.isEmpty {
                    Text("本机档案操作记录不可用，请稍后重试。").font(.footnote).foregroundStyle(.secondary)
                }
                if offers.contains(where: { $0.quote.price.isFree && canRequest($0.variant) }) ||
                    operations.values.contains(where: { $0.state == .ready || $0.downloadJobID != nil }) {
                    DownloadDestinationFields(model: destination, downloadSheet: true, archive: true,
                                              folderSectionTitle: "保存到文件夹")
                        .disabled(blocked || loading)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("归档下载").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() }.disabled(blocked) }
                ToolbarItem(placement:.confirmationAction) { Button("刷新") { loading = true; reload = UUID() }.disabled(loading || blocked) }
            }
            .task(id: reload) {
                // Reappearing with the same task ID isn't another tap on Refresh.
                guard !Task.isCancelled else { return }
                let manual = reload != handledRefresh
                handledRefresh = reload
                await load(manual: manual)
            }
            .alert(confirmation?.title ?? "", item: $confirmation) { action in
                switch action {
                case .create(let offer, let previous):
                    Button("确认创建") { Task { await create(offer, replacing: previous) } }
                case .stopWaiting(let variant):
                    Button("停止本地等待", role: .destructive) { Task { await cancel(variant) } }
                }
                Button("取消", role: .cancel) {}
            } message: { action in
                switch action {
                case .create(let offer, let previous):
                    if previous?.purchaseAttempted == true {
                        Text("网站当前报价为 \(offer.priceLabel)。之前的档案可能已过期，确认后可能再次扣费。报价变化时会停止提交。")
                    } else {
                        Text("网站当前报价为 \(offer.priceLabel)。确认后可能消耗网站额度。报价变化时会停止提交。")
                    }
                case .stopWaiting:
                    Text("这会清除本机保存的准备地址，之后无法在应用内继续核对。网站任务与可能产生的费用不会撤销。")
                }
            }
            .interactiveDismissDisabled(blocked)
        }.presentationDetents([.medium])
    }
    private func localState(_ variant: DownloadVariant) -> DownloadJobState? {
        variant == .original ? local.original : local.display
    }
    private func canRequest(_ variant: DownloadVariant) -> Bool {
        !cards.interrupted.contains(variant) && localState(variant) == nil &&
            (operations[variant]?.acceptsNewOffer ?? true)
    }
    private func archiveCard(_ variant: DownloadVariant, offer: ArchiveOffer?) -> some View {
        let operation = operations[variant]
        let interrupted = cards.interrupted.contains(variant)
        let prepared = operation.map { cards.isPrepared($0) } ?? false
        return VStack(spacing: 9) {
            Text(variant == .original ? "原始档案" : "重采样档案")
            VStack(spacing: 2) {
                if interrupted {
                    Text("待刷新").foregroundStyle(.secondary)
                } else if prepared || offer?.quote.price.isFree == true {
                    Text("免费")
                } else if let offer {
                    Text(offer.quote.price.isKnown ? offer.priceLabel : "价格未知")
                        .foregroundStyle(offer.quote.price.isKnown ? Color.primary : Color.secondary)
                } else {
                    Text(operation?.state == .waiting ? "准备中" : "待刷新").foregroundStyle(.secondary)
                }
                Text(cards.sizeLabel(variant) ?? "—").foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Group {
                if interrupted {
                    Text("返回超时").foregroundStyle(.secondary)
                        .accessibilityHint("请点右上角刷新，不会自动再次提交")
                } else if let offer, canRequest(variant) {
                    offerAction(offer, replacing: operation)
                } else if let operation {
                    operationAction(operation)
                } else {
                    Text("下载页已有此档案。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .font(.body)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 6)
        .padding(.vertical, 14)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    @ViewBuilder private func offerAction(_ offer: ArchiveOffer, replacing previous: ArchiveOperation?) -> some View {
        let price = offer.quote.price
        if price.isKnown {
            Button {
                if price.isFree {
                    Task { await create(offer, replacing: previous) }
                } else {
                    confirmation = .create(offer, previous)
                }
            } label: {
                Text(price.isFree ? "下载" : "创建档案").appAccentForeground()
            }
            .disabled(blocked || loading || services.archiveOperations == nil ||
                      (price.isFree && (!destination.loaded || destination.selectedFolderMissing)))
        } else {
            Text("无法识别报价，请刷新后重试。").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func operationAction(_ operation: ArchiveOperation) -> some View {
        let variant = operation.variant
        if let state = localState(variant) {
            if state == .completed {
                Text("已下载，可在下载页离线阅读。").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("下载页已有此档案。").font(.footnote).foregroundStyle(.secondary)
                if operation.state == .paused { downloadAction(operation) }
            }
        } else if operation.state == .waiting {
            waitingActions(variant)
        } else if cards.isPrepared(operation) {
            downloadAction(operation)
        } else {
            Text(statusText(operation)).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func waitingActions(_ variant:DownloadVariant)->some View {
        VStack(spacing: 8) {
            Button {
                Task { await poll(variant) }
            } label: {
                Text("核对准备状态").appAccentForeground()
            }.disabled(blocked || loading)
            Button("停止本地等待") { confirmation = .stopWaiting(variant) }.disabled(blocked || loading)
        }.font(.footnote)
    }
    @ViewBuilder private func downloadAction(_ operation: ArchiveOperation) -> some View {
        if operation.state == .ready || operation.state == .paused && operation.downloadJobID != nil {
            Button {
                Task { await startDownload(operation) }
            } label: {
                Text(operation.state == .paused ? "继续下载" : "下载")
                    .appAccentForeground()
            }
            .disabled(blocked || loading || !destination.loaded || services.archiveOperations == nil ||
                (operation.downloadJobID == nil && destination.selectedFolderMissing))
        }
    }
    private func statusText(_ operation:ArchiveOperation)->String {
        switch operation.state {
        case .transferring: "下载页正在获取归档文件；尚不能离线阅读。"
        case .verifying,.extracting: "下载页正在校验并导入图片；尚不能离线阅读。"
        case .creating: "正在提交，请稍候。"
        case .creationUnknown: "未收到创建回执，请刷新报价。"
        case .paused: "等待已中断，请刷新报价。"
        case .cancelled: "已停止等待，请刷新报价。"
        default: "请刷新获取当前报价。"
        }
    }
    private func load(manual: Bool = false) async {
        // Only a user refresh may recheck a timed-out preparation address, never the POST.
        let pending = operations.filter { manual && cards.interrupted.contains($0.key) && $0.value.state == .waiting }
        loading=true; message=nil; local=ArchiveDownloadStatus()
        operations = pending
        cards.beginRefresh()
        defer { if !Task.isCancelled { loading=false } }
        do {
            var found:[DownloadVariant:ArchiveOperation]=[:]
            if let service=services.archiveOperations {
                for variant in [DownloadVariant.display,.original] {
                    if let operation=try await service.status(request:request,variant:variant) { found[variant]=operation }
                }
            }
            try Task.checkCancellation()
            let account = request.scope.storage.accountID
            let states = try await services.database.galleryDetailDownloadStates(
                galleryID: request.reference.key.galleryID, account: account)
            try Task.checkCancellation()
            await destination.load()
            try Task.checkCancellation()
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            operations = found
            local = states.archives
            let fresh=try await ArchiveQuoteService(client:services.client,sessions:services.sessions).read(request)
            try Task.checkCancellation()
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            cards.receive(fresh, manual: manual, operations: found)
            if let service = services.archiveOperations {
                for (variant, previous) in pending {
                    try Task.checkCancellation()
                    guard let current = found[variant], current.id == previous.id,
                          current.state == .waiting else { continue }
                    await checkPreparation(current, service: service)
                }
            }
            if fresh.isEmpty && operations.isEmpty && cards.interrupted.isEmpty {
                message = "当前没有可用的归档档位。"
            }
        } catch is CancellationError {}
        catch AppError.cancelled {}
        catch AppError.staleSession { message="会话已变化，请关闭后重新打开。" }
        catch AppError.authenticationRequired { message="请登录并启用在线访问后查看报价。" }
        catch AppError.quotaExceeded { message="网站提示额度不足，暂时无法获取报价。" }
        catch AppError.accessDenied { message="网站暂不允许访问归档下载报价。" }
        catch AppError.parseMismatch { message="暂时无法识别归档下载报价，请稍后刷新。" }
        catch { message="报价请求失败，请稍后刷新。" }
    }
    private func create(_ offer: ArchiveOffer, replacing previous: ArchiveOperation?) async {
        let variant = offer.variant
        guard !blocked, !loading, let service = services.archiveOperations, canRequest(variant),
              operations[variant] == previous, offers.contains(where: { $0.quote == offer.quote }),
              !offer.quote.price.isFree || destination.loaded && !destination.selectedFolderMissing else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            if offer.quote.price.isFree {
                await destination.load()
                try Task.checkCancellation()
                guard destination.error == nil, !destination.selectedFolderMissing else { return }
            }
            let operation = try await service.create(confirmed: offer, request: request, replacing: previous)
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            operations[variant] = operation
            cards.record(operation)
            if operation.state == .ready && offer.quote.price.isFree {
                await enqueue(operation, service: service)
            }
        } catch ArchiveContractError.quoteChanged {
            await load()
            if message == nil { message = "报价已变化，请核对当前档位。" }
        } catch ArchiveContractError.expired {
            await load()
            if message == nil { message = "报价已过期，请按新报价重新选择。" }
        } catch AppError.staleSession { message="会话已变化，请重新打开。" }
        catch AppError.authenticationRequired { message="请先登录并启用在线访问。" }
        catch is CancellationError {}
        catch {
            cards.invalidate(variant, error: error)
            let stored = try? await service.status(request: request, variant: variant)
            guard (try? await services.sessions.current().scope) == request.scope, !Task.isCancelled else { return }
            operations[variant] = stored
            if !cards.interrupted.contains(variant) && stored?.state != .waiting && stored?.state != .creationUnknown {
                message = "未能完成请求，请刷新报价。不会自动再次提交。"
            }
        }
    }
    private func poll(_ variant: DownloadVariant) async {
        guard !blocked, !loading, let service = services.archiveOperations,
              let operation = operations[variant], operation.state == .waiting else { return }
        busy = true
        message = nil
        defer { busy = false }
        await checkPreparation(operation, service: service)
    }
    private func checkPreparation(_ previous: ArchiveOperation, service: ArchiveOperationService) async {
        let variant = previous.variant
        do {
            let operation = try await service.poll(request: request, variant: variant, expectedOperationID: previous.id)
            guard try await services.sessions.current().scope == request.scope, !Task.isCancelled,
                  operations[variant]?.id == previous.id else { return }
            operations[variant] = operation
            cards.record(operation)
            if operation.state == .waiting { message = "尚未确认准备完成，请稍后再核对。" }
        } catch ArchiveContractError.pollNotDue { message = "请稍后再刷新。" }
        catch is CancellationError {}
        catch AppError.cancelled {}
        catch AppError.staleSession { message = "会话已变化，请重新打开。" }
        catch {
            guard (try? await services.sessions.current().scope) == request.scope, !Task.isCancelled,
                  operations[variant]?.id == previous.id else { return }
            cards.invalidate(variant, error: error)
            if !cards.interrupted.contains(variant) { message = "暂时无法核对准备状态，请稍后刷新。" }
        }
    }
    private func cancel(_ variant:DownloadVariant) async {
        guard !blocked, !loading, let service=services.archiveOperations else {return}
        busy=true;defer {busy=false}
        do {
            _ = try await service.cancelLocalWait(request: request, variant: variant)
            await load()
        }
        catch { message="暂时无法停止本地等待，请稍后重试。" }
    }
    private func startDownload(_ operation: ArchiveOperation) async {
        guard !blocked, !loading, operations[operation.variant] == operation,
              !cards.interrupted.contains(operation.variant),
              operation.state == .paused || cards.isPrepared(operation),
              let service = services.archiveOperations else { return }
        busy = true
        message = nil
        defer { busy = false }
        await enqueue(operation, service: service)
    }
    private func enqueue(_ operation: ArchiveOperation, service: ArchiveOperationService) async {
        guard destination.loaded, operation.downloadJobID != nil || !destination.selectedFolderMissing else { return }
        let variant = operation.variant
        let folder = destination.selectedFolderID
        do {
            let result = try await service.enqueueDownloadResult(request: request, summary: summary, variant: variant,
                destinationFolderID: folder, metadata: metadata, galleryInfo: galleryInfo,
                expectedOperationID: operation.id)
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            if case .inserted = result {
                DownloadFolderPreferences.shared.remember(folder, account: request.scope.storage.accountID)
            }
            dismiss()
        } catch is CancellationError {
            message="建立任务已取消，请在下载页核对。"
        } catch AppError.staleSession { message="会话已变化，请重新打开后核对本机档案。" }
        catch AppError.storageFull {
            message="本机可用空间不足，未建立归档任务。"
        }
        catch DownloadLibraryError.folderNotFound {
            message="所选文件夹已删除，请刷新后重新选择保存位置。未自动改为未分组。"
        }
        catch {
            message="归档任务未能建立，请核对下载页；不会再次创建网站档案。"
        }
    }
}

// List draws its own background behind the HStack. Clip that row, not just its contents.
private struct ArchiveQuoteRowMask: UIViewRepresentable {
    static let gap: CGFloat = 12
    let split: Bool

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.accessibilityElementsHidden = true
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) { marker.split = split }
    static func dismantleUIView(_ marker: Marker, coordinator: ()) { marker.split = false }

    final class Marker: UIView {
        private weak var maskedRow: UIView?
        private let outline = CAShapeLayer()
        var split = false { didSet { updateMask() } }

        override func didMoveToWindow() { super.didMoveToWindow(); updateMask() }
        override func layoutSubviews() { super.layoutSubviews(); updateMask() }

        private var enclosingRow: UIView? {
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) {
                if view is UICollectionViewCell || view is UITableViewCell { return view }
                ancestor = view.superview
            }
            return nil
        }

        private func detach() {
            if let row = maskedRow, row.layer.mask === outline { row.layer.mask = nil }
            maskedRow = nil
        }

        private func updateMask() {
            guard split, window != nil, let row = enclosingRow,
                  row.bounds.width > ArchiveQuoteRowMask.gap, !row.bounds.isEmpty else {
                detach()
                return
            }
            if maskedRow !== row { detach() }
            // Never replace a mask owned by the list or clear one on a reused cell.
            guard row.layer.mask == nil || row.layer.mask === outline else { return }
            guard row.layer.mask !== outline || outline.frame != row.bounds else { return }

            let size = row.bounds.size
            let width = (size.width - ArchiveQuoteRowMask.gap) / 2
            let card = RoundedRectangle(cornerRadius: 20, style: .continuous)
            var path = Path()
            for x in [CGFloat.zero, size.width - width] {
                path.addPath(card.path(in: CGRect(x: x, y: 0, width: width, height: size.height)))
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outline.frame = row.bounds
            outline.path = path.cgPath
            row.layer.mask = outline
            CATransaction.commit()
            maskedRow = row
        }
    }
}
