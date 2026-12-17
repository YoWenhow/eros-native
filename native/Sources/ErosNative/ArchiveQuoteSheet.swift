import SwiftUI
import ErosCore
import ErosServices

struct ArchiveQuoteSheet: View {
    let services: AppContainer
    let request: GalleryRequest
    let summary: GallerySummary
    let metadata: DownloadLibraryMetadata
    let galleryInfo: DownloadGalleryInfo?
    @Environment(\.dismiss) private var dismiss
    @State private var offers:[ArchiveOffer]=[]
    @State private var operations:[DownloadVariant:ArchiveOperation]=[:]
    @State private var local = ArchiveDownloadStatus()
    @State private var verifiedHere: Set<UUID> = []
    @State private var loading=true
    @State private var busy=false
    @State private var message:String?
    @State private var reload=UUID()
    @State private var confirmation: Confirmation?
    @State private var folders:[DownloadFolder]=[]
    @State private var destinationFolderID:DownloadFolderID?
    @State private var destinationLoaded = false

    private var selectedFolderMissing: Bool {
        destinationFolderID.map { id in !folders.contains { $0.id == id } } ?? false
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
                ForEach(offers,id:\.variant) { offer in offerRow(offer) }
                ForEach([DownloadVariant.display,.original],id:\.self) { variant in
                    if !offers.contains(where:{$0.variant == variant}),let operation=operations[variant] {
                        VStack(alignment:.leading,spacing:8) {
                            Text(variant == .original ? "原始档案" : "重采样档案")
                            operationRow(operation)
                        }.padding(.vertical,4)
                    }
                }
                if services.archiveOperations == nil && !offers.isEmpty {
                    Text("本机档案操作记录不可用，请稍后重试。").font(.footnote).foregroundStyle(.secondary)
                }
                if !offers.isEmpty {
                    Text("提交前会重新核对网站报价。免费档案准备好后直接加入下载页，收费档案需先确认价格。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if offers.contains(where: { $0.quote.price.isFree && canRequest($0.variant) }) ||
                    operations.values.contains(where: { $0.state == .ready || $0.downloadJobID != nil }) {
                    Section("保存到文件夹") {
                        DownloadFolderChoices(folders: folders, selection: destinationFolderID) {
                            destinationFolderID = $0
                        }
                        .disabled(busy || loading)
                        if selectedFolderMissing {
                            Text("所选文件夹已失效，请重新选择").foregroundStyle(.red)
                        }
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("归档下载").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() }.disabled(busy) }
                ToolbarItem(placement:.confirmationAction) { Button("刷新") { reload=UUID() }.disabled(loading || busy) }
            }
            .task(id:reload) { await load() }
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
            .interactiveDismissDisabled(busy)
        }.presentationDetents([.medium,.large])
    }
    private func localState(_ variant: DownloadVariant) -> DownloadJobState? {
        variant == .original ? local.original : local.display
    }
    private func canRequest(_ variant: DownloadVariant) -> Bool {
        localState(variant) == nil && (operations[variant]?.acceptsNewOffer ?? true)
    }
    @ViewBuilder private func offerRow(_ offer: ArchiveOffer) -> some View {
        let variant = offer.variant
        let previous = operations[variant]
        let price = offer.quote.price
        VStack(alignment: .leading, spacing: 9) {
            Text(variant == .original ? "原始档案" : "重采样档案")
            HStack {
                Text(price.isFree ? "免费" : price.isKnown ? offer.priceLabel : "价格未知")
                    .foregroundStyle(price.isKnown ? Color.primary : Color.secondary)
                Spacer()
                Text(offer.quote.sizeLabel).foregroundStyle(.secondary)
            }.font(.subheadline)
            if canRequest(variant) {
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
                    .disabled(busy || loading || services.archiveOperations == nil ||
                              (price.isFree && (!destinationLoaded || selectedFolderMissing)))
                } else {
                    Text("无法识别报价，请刷新后重试。").font(.footnote).foregroundStyle(.secondary)
                }
            } else if let previous {
                operationRow(previous)
            } else {
                Text("下载页已有此档案。").font(.footnote).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4)
    }
    @ViewBuilder private func operationRow(_ operation: ArchiveOperation) -> some View {
        let variant = operation.variant
        if let state = localState(variant) {
            if state == .completed {
                Text("已下载，可在下载页离线阅读。").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("下载页已有此档案。").font(.footnote).foregroundStyle(.secondary)
                if operation.state == .paused { downloadAction(operation) }
            }
        } else if operation.state == .waiting {
            Text(statusText(operation)).font(.footnote).foregroundStyle(.secondary)
            waitingActions(variant)
        } else if operation.state == .ready && !verifiedHere.contains(operation.id) {
            Text("请刷新获取当前报价。").font(.footnote).foregroundStyle(.secondary)
        } else if operation.state == .ready && operation.downloadJobID == nil {
            Text(statusText(operation)).font(.footnote).foregroundStyle(.secondary)
            downloadAction(operation)
        } else {
            Text(statusText(operation)).font(.footnote).foregroundStyle(.secondary)
        }
    }
    private func waitingActions(_ variant:DownloadVariant)->some View {
        HStack {
            Button {
                Task { await poll(variant) }
            } label: {
                Text("核对准备状态").appAccentForeground()
            }.disabled(busy || loading)
            Spacer()
            Button("停止本地等待") { confirmation = .stopWaiting(variant) }.disabled(busy || loading)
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
            .disabled(busy || loading || !destinationLoaded || services.archiveOperations == nil ||
                (operation.downloadJobID == nil && selectedFolderMissing))
                .font(.footnote)
        }
    }
    private func statusText(_ operation:ArchiveOperation)->String {
        switch operation.state {
        case .waiting: "服务器正在准备档案，请稍后核对。"
        case .ready: "服务器已准备好档案；尚未保存在本机。"
        case .transferring: "下载页正在获取归档文件；尚不能离线阅读。"
        case .verifying,.extracting: "下载页正在校验并导入图片；尚不能离线阅读。"
        case .creating: "正在提交，请稍候。"
        case .creationUnknown: "未收到创建回执，请刷新报价。"
        case .paused: "等待已中断，请刷新报价。"
        case .cancelled: "已停止等待，请刷新报价。"
        default: "请刷新获取当前报价。"
        }
    }
    private func load() async {
        loading=true; message=nil; offers=[]; operations=[:]; local=ArchiveDownloadStatus()
        verifiedHere.removeAll()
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
            let latestFolders = try await services.database.listFolders(account: account)
            let initialDefault = destinationLoaded ? nil : try await services.database.loadDefaultFolder(account: account)
            try Task.checkCancellation()
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            operations = found
            local = states.archives
            folders = latestFolders
            if !destinationLoaded {
                destinationFolderID = DownloadFolderPreferences.shared.initialFolderID(
                    defaultFolderID: initialDefault, folders: latestFolders, account: account)
                destinationLoaded = true
            }
            // D10: never silently redirect an already-open destination after
            // deletion. Keep its invalid selection visible until the user chooses.
            let fresh=try await ArchiveQuoteService(client:services.client,sessions:services.sessions).read(request)
            try Task.checkCancellation()
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            offers = fresh
            if fresh.isEmpty { message = "当前没有可用的归档档位。" }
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
        guard !busy, !loading, let service = services.archiveOperations, canRequest(variant),
              operations[variant] == previous, offers.contains(where: { $0.quote == offer.quote }),
              !offer.quote.price.isFree || destinationLoaded && !selectedFolderMissing else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let operation = try await service.create(confirmed: offer, request: request, replacing: previous)
            guard try await services.sessions.current().scope == request.scope else { throw AppError.staleSession }
            try Task.checkCancellation()
            operations[variant] = operation
            offers.removeAll { $0.variant == variant }
            if operation.state == .ready { verifiedHere.insert(operation.id) }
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
            // Invalidate the displayed offer. A fresh GET and a new user action
            // are required even if the previous POST never returned a receipt.
            offers.removeAll { $0.variant == variant }
            operations[variant] = try? await service.status(request: request, variant: variant)
            if operations[variant]?.state != .waiting && operations[variant]?.state != .creationUnknown {
                message = "未能完成请求，请刷新报价。不会自动再次提交。"
            }
        }
    }
    private func poll(_ variant:DownloadVariant) async {
        guard !busy,let service=services.archiveOperations else {return}
        busy=true;message=nil;defer {busy=false}
        do {
            let operation=try await service.poll(request:request,variant:variant)
            operations[variant]=operation
            if operation.state == .ready {
                verifiedHere.insert(operation.id)
                offers.removeAll { $0.variant == variant }
            }
            if operation.state == .waiting { message="尚未确认准备完成，请稍后再核对。" }
        } catch ArchiveContractError.pollNotDue { message="请等待服务器准备，稍后再试。" }
        catch { message="暂时无法核对准备状态，请稍后刷新。" }
    }
    private func cancel(_ variant:DownloadVariant) async {
        guard !busy,let service=services.archiveOperations else {return}
        busy=true;defer {busy=false}
        do {
            _ = try await service.cancelLocalWait(request: request, variant: variant)
            await load()
        }
        catch { message="暂时无法停止本地等待，请稍后重试。" }
    }
    private func startDownload(_ operation: ArchiveOperation) async {
        guard !busy, !loading, operations[operation.variant] == operation,
              operation.state == .paused || verifiedHere.contains(operation.id),
              let service = services.archiveOperations else { return }
        busy = true
        message = nil
        defer { busy = false }
        await enqueue(operation, service: service)
    }
    private func enqueue(_ operation: ArchiveOperation, service: ArchiveOperationService) async {
        guard destinationLoaded, operation.downloadJobID != nil || !selectedFolderMissing else { return }
        let variant = operation.variant
        let folder = destinationFolderID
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
