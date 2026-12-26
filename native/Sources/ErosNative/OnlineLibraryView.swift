import SwiftUI
import ErosCore
import ErosSession
import ErosServices
import ErosNetworking
import ErosPersistence

private struct NativeDownloadSite {
    let sessions: AccountDownloadSession
    let client: HTTPClient
    let images: LiveImagePageResolver
    let context: DownloadSiteContext

    init(site: Site, manager: SessionManager, policy: NetworkPolicy) {
        sessions = AccountDownloadSession(manager: manager, site: site)
        client = HTTPClient(transport: URLSessionTransport(policy: policy, credentials: sessions), policy: policy)
        images = LiveImagePageResolver(client: client, sessions: sessions, policy: policy, retriesSiteReads: false)
        context = DownloadSiteContext(sessions: sessions,
            galleries: LiveGalleryRepository(client: client, sessions: sessions, policy: policy))
    }
}

@MainActor final class OnlineLibraryModel: ObservableObject {
    let sessions: SessionManager
    private let storageLayout: StorageLayout
    private(set) lazy var detailRouter = GalleryDetailRouter(sessions: sessions) { [weak self, sessions] request in
        guard let isolated = try await sessions.preferredEHDetailsSession(origin: request.scope, allowsOfflinePages: true)
        else { return nil }
        let scope = try await isolated.current().scope
        let reference = request.reference.onSite(.eh)
        let alternate = try GalleryRequest(reference: reference, scope: scope)
        let policy = NetworkPolicy()
        let cache = await self?.services?.storage?.pageCache
        let repository = LiveGalleryRepository(client: isolated.readClient(policy: policy), sessions: isolated, pageCache: cache)
        return GalleryDetailReadSource(request: alternate, repository: repository)
    }
    private let downloadRecovery: BackgroundDownloadRecovery
    @Published private(set) var storagePhase: NativeStoragePhase = .running
    @Published private(set) var storageMigration: DownloadStorageMigration?
    @Published private(set) var storageMigrationMessage: String?
    @Published private(set) var sharedDownloadPlan: SharedDownloadPlan?
    private var sharedPreparationID: UUID?
    @Published private(set) var maintenanceBusy = false
    @Published private(set) var canReviewPublicDownloads = false
    private var retiringServices: AppContainer?
    var storageCopies: StorageCopyExchange { StorageCopyExchange(layout: storageLayout) }
    var downloadReconciliation: DownloadFileReconciliation {
        DownloadFileReconciliation(layout: storageLayout, validate: { try DownloadImageValidation.validate($0) })
    }
    @Published var sources: LibrarySourcesViewModel?
    var feed: LibraryViewModel? { sources?.current }
    @Published var search: SearchViewModel?
    @Published var state: SessionState?
    @Published private(set) var downloadScope: SessionScope?
    @Published private(set) var exAvailable = false
    @Published var preparationError: String? {
        didSet { offersAccountVerification = false }
    }
    private(set) var offersAccountVerification = false
    @Published var preferencesError: String?
    @Published var preparing = false
    @Published var profileSwitching=false
    @Published private(set) var localOnly=false
    @Published var profileNavigationGeneration=UUID()
    @Published private(set) var services: AppContainer?
    let previews: PreviewImageLoader
    private(set) var readerPipeline: ImagePipeline?
    private(set) var downloads: DownloadCoordinator?
    private let startup=AppStartupTask()
    private var bootstrapped=false
    private var listener: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var renewal: Task<Void, Never>?
    init(sessions: SessionManager, storageLayout: StorageLayout = .production) {
        self.sessions = sessions
        self.storageLayout = storageLayout
        downloadRecovery = storageLayout == .production ? NativeDownloadRecovery.production : NativeDownloadRecovery.make(layout: storageLayout)
        previews = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy,
                                      diskCacheRoot: storageLayout.previewImages)
    }

    var canEnterStorageMaintenance: Bool {
        storagePhase == .running && bootstrapped && !preparing && !profileSwitching && services?.storage != nil
    }

    func enterStorageMaintenance() async {
        guard canEnterStorageMaintenance, let services, let storage = services.storage else { return }
        storagePhase = .stopping
        renewal?.cancel(); renewal = nil
        storage.lease.revoke()
        BackgroundDownloads.shared.parkForMaintenance()
        retiringServices = services
        let coordinator = downloads
        let pipeline = readerPipeline
        bootstrapped = false
        loading?.cancel()
        sources?.reset()
        search?.resetForScopeChange()
        sources = nil
        search = nil
        state = nil
        downloadScope = nil
        exAvailable = false
        profileNavigationGeneration = UUID()
        self.services = nil
        downloads = nil
        readerPipeline = nil
        LocalRulesCatalog.shared.use(nil)
        TranslationSettingsModel.shared.use(nil)

        async let stopPages: Void = coordinator?.stopForMaintenance() ?? ()
        async let stopArchives: Void = services.archiveOperations?.stopTransfersForMaintenance() ?? ()
        await pipeline?.cancelPendingRequests()
        _ = await (stopPages, stopArchives)
        await closeRetiringStorage()
    }

    func retryStorageStop() async {
        guard case .stopFailed = storagePhase else { return }
        storagePhase = .stopping
        renewal?.cancel(); renewal = nil
        await closeRetiringStorage()
    }

    private func closeRetiringStorage() async {
        guard let storage = retiringServices?.storage else { return }
        do {
            try await storage.closeForMaintenance()
            retiringServices = nil
            if storageLayout.requiresSharedDownloads {
                storagePhase = .reopening
                await prepare(resuming: true)
            } else {
                await showStorageMaintenance()
            }
        } catch PersistenceError.checkpointBusy {
            storagePhase = .stopFailed("数据库仍有读取操作，请等待后重试。")
        } catch {
            storagePhase = .stopFailed("本机资料库暂时无法关库，请确认设备已解锁后重试。")
        }
    }

    private func showStorageMaintenance(message: String? = nil) async {
        storageMigrationMessage = message
        storageMigration = nil
        canReviewPublicDownloads = false
        do {
            storageMigration = try await DownloadStorageMigration.available(in: storageLayout)
            canReviewPublicDownloads = try await downloadReconciliation.hasRegisteredRoot()
        } catch {
            storageMigrationMessage = "无法读取存储控制记录。请确认设备已解锁后重试。"
        }
        storagePhase = .maintenance
    }

    func migrateDownloadStorage(_ action: DownloadStorageMigration) async {
        guard storagePhase == .maintenance, !maintenanceBusy, storageMigration == action else { return }
        storagePhase = .migrating(action)
        storageMigrationMessage = nil
        do {
            try await action.perform(in: storageLayout, validateImage: { try DownloadImageValidation.validate($0) })
        } catch DownloadStorageMigrationError.insufficientSpace {
            await showStorageMaintenance(message: "剩余空间不足，请释放空间后重试。")
            return
        } catch DownloadStorageMigrationError.destinationExists {
            await showStorageMaintenance(message: "目标下载目录已存在，请移走该目录后重试。")
            return
        } catch DownloadStorageMigrationError.invalidMedia, DownloadStorageMigrationError.mediaChanged {
            await showStorageMaintenance(message: "下载文件未通过校验，请核对目录后重试，或重开当前资料库。")
            return
        } catch is CancellationError {
            await showStorageMaintenance()
            return
        } catch {
            await showStorageMaintenance(message: "暂时无法切换下载目录，请确认设备已解锁后重试。")
            return
        }
        storageMigration = nil
        storagePhase = .reopening
        await prepare(resuming: true)
    }

    func withClosedStorage<Value: Sendable>(_ work: (AccountID) async throws -> Value) async throws -> Value {
        guard storagePhase == .maintenance, !maintenanceBusy else { throw StorageMaintenanceError.controlBusy }
        maintenanceBusy = true
        defer { maintenanceBusy = false }
        let scope = try await sessions.current().scope
        return try await work(scope.storage.accountID)
    }

    func observePublicDownloadFiles() async {
        guard let storage = services?.storage, let root = storage.publicDownloads else { return }
        let presenter = NativeDownloadFilePresenter(directory: storage.layout.downloads)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                for await _ in root.invalidationEvents() {
                    await self?.refreshPublicDownloadFiles(observing: storage)
                }
            }
            defer { group.cancelAll() }
            await refreshPublicDownloadFiles()
            for await _ in presenter.events {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard services?.storage === storage, storagePhase == .running else { return }
                await refreshPublicDownloadFiles()
            }
        }
    }

    func refreshPublicDownloadFiles(observing expected: LibraryStorage? = nil) async {
        guard canEnterStorageMaintenance, let storage = services?.storage, let root = storage.publicDownloads,
              expected == nil || expected === storage else { return }
        do {
            try root.check()
            await storage.database.invalidateObservedDownloadFiles()
        } catch {
            // A writer may have already revoked this generation even if the
            // original directory has since been put back.
            guard !storage.lease.isActive else { return }
            // Detaching the invalid generation cancels the view's file
            // observation task. The admitted repair must still finish.
            let repair = Task { await enterStorageMaintenance() }
            await repair.value
            if storagePhase == .maintenance {
                storageMigrationMessage = "公开下载目录曾失效。请确认原目录已放回，再重开资料库。"
            }
        }
    }

    func resumeStorage() async {
        guard !maintenanceBusy else { return }
        switch storagePhase {
        case .maintenance, .reopenFailed: break
        default: return
        }
        storagePhase = .reopening
        await prepare(resuming: true)
    }
    func applyPreferences(downloadsChanged: Bool = true, imagesChanged: Bool = true, pagesChanged: Bool = true) async {
        preferencesError = nil
        if downloadsChanged { await applyDownloadConcurrency() }
        await applyCachePreferences(imagesChanged: imagesChanged, pagesChanged: pagesChanged)
    }

    private func applyDownloadConcurrency() async {
        do {
            let preferences = PreferencesStore.shared.value
            try await downloads?.setConcurrency(preferences.downloadConcurrency, pagesPerGallery: preferences.downloadPagesPerGallery)
            let archivePreferences = PreferencesStore.shared.value
            try await services?.archiveOperations?.setDownloadLimits(
                galleries: archivePreferences.archiveDownloadConcurrency, threads: archivePreferences.archiveDownloadThreads
            )
        } catch {
            preferencesError = "下载并行数暂未应用，请重试或重新打开应用。"
            await AppLog.shared.record(.preferencesApplyFailed)
        }
    }

    private func applyCachePreferences(imagesChanged: Bool = true, pagesChanged: Bool = true) async {
        if imagesChanged { await applyImageCachePreferences() }
        if pagesChanged {
            do { try await services?.storage?.pageCache.configure(mebibytes: PreferencesStore.shared.value.pageCacheMiB) }
            catch {
                preferencesError = "页面缓存容量暂未应用，请重试或重新打开应用。"
                await AppLog.shared.record(.preferencesApplyFailed)
            }
        }
    }

    private func applyImageCachePreferences() async {
        do {
            try await ImageCacheBudget.shared.configure(roots: [storageLayout.readerImages, storageLayout.previewImages],
                                                        mebibytes: PreferencesStore.shared.value.cacheMiB)
            try await readerPipeline?.setDiskBudget(mebibytes: PreferencesStore.shared.value.cacheMiB)
        } catch {
            preferencesError = "缓存容量暂未应用，请重试或重新打开应用。"
            await AppLog.shared.record(.preferencesApplyFailed)
        }
    }
    private var startupContext:LibraryStartupContext {
        LibraryStartupContext(initialized:bootstrapped,permitsNetwork:!localOnly && state?.permitsNetwork != false,
            preparationFailed:preparationError != nil,profileSwitching:profileSwitching,preparing:preparing)
    }
    var canOpenLocalLibrary:Bool {startupContext.canOpenLocalLibrary}
    var canRequestNetwork:Bool {startupContext.canRequestNetwork && state?.permitsNetwork==true}
    func start() async {
        await startup.runLibrary(context:{self.startupContext},prepare:{await self.prepare()},loadOnline:{await self.loadSources()})
    }
    func retryAfterFirstUnlock() async {
        guard case .waitingForFirstUnlock = storagePhase else { return }
        await startup.run {
            guard case .waitingForFirstUnlock(let resuming) = self.storagePhase,
                  NativeProtectedStorage.isAvailable else { return }
            self.storagePhase = resuming ? .reopening : .running
            await self.prepare(resuming: resuming)
        }
    }

    private enum RestoreCheck { case settled, renew, failed }

    private func verifyRestoredAccount(_ snapshot: SessionSnapshot) async throws -> RestoreCheck {
        guard snapshot.activeProfile != nil, snapshot.cookieCount > 0, snapshot.status != .authenticated else {
            return .settled
        }
        try Task.checkCancellation()
        do {
            let transport = bootstrapped ? nil : services?.client.transport as? URLSessionTransport
            let plan: LibrarySessionPlan
            if bootstrapped { plan = .verify }
            else { plan = try await sessions.prepareLibrarySession(snapshot) }
            if plan == .reuse { return .settled }
            if plan == .renew, snapshot.state.scope.storage.site == .eh,
               let source = try? LibrarySourcePreferences().load(scope: snapshot.state.scope.storage),
               source != .watched {
                // Live public lists may proceed. No protected cache, account action
                // or download permission is derived from an overdue verification.
                return .renew
            }
            // EX and watched lists require a positive authorization before publication.
            try await sessions.verifyAccountSession(ifCurrent: snapshot, reusing: transport, renewing: plan == .renew)
            return .settled
        } catch is CancellationError { throw CancellationError() }
        catch { return .failed }
    }

    private func renewInBackground(_ snapshot: SessionSnapshot, storage: LibraryStorage) {
        renewal?.cancel()
        let transport = services?.client.transport as? URLSessionTransport
        renewal = Task(priority: .utility) { [weak self, sessions] in
            guard !Task.isCancelled, storage.lease.isActive else { return }
            do {
                try await sessions.verifyAccountSession(ifCurrent: snapshot, reusing: transport, renewing: true)
            } catch is CancellationError { return }
            catch AppError.staleSession { return }
            catch {
                // Do not turn a temporary transport failure into a logout or
                // extend the proof. Reuse the existing explicit retry path.
                guard let self, !Task.isCancelled, storage.lease.isActive,
                      self.services?.storage === storage, self.state?.scope == snapshot.state.scope,
                      !self.profileSwitching, self.storagePhase == .running,
                      let live = try? await sessions.snapshot(), live.state.scope == snapshot.state.scope,
                      live.status == .needsVerification, !Task.isCancelled,
                      self.services?.storage === storage, !self.profileSwitching else { return }
                if self.feed?.items.isEmpty != false && self.feed?.initialLoading != true {
                    self.preparationError = "暂时无法验证账号，请检查网络后重试。也可在设置中打开当前账号。"
                }
            }
        }
    }

    private func prepare(resuming: Bool = false) async {
        guard !preparing, storagePhase == .running || resuming else { return }
        guard NativeProtectedStorage.isAvailable else {
            storagePhase = .waitingForFirstUnlock(resuming: resuming)
            return
        }
        preparing = true; preparationError = nil
        do {
            // Keychain restore is local. Keep its result private until recovery has a live lease.
            async let restored: Void = sessions.restore()
            let generation: BackgroundDownloadRecovery.Generation
            do {
                generation = try await downloadRecovery.prepare(protectedStorageAvailable: true, resuming: resuming)
            } catch StorageMaintenanceError.sharedDownloadsNeedPreparation {
                storagePhase = .preparingSharedDownloads
                let id = UUID()
                sharedPreparationID = id
                sharedDownloadPlan = nil
                try await downloadRecovery.prepareSharedDownloads { [weak self] plan in
                    Task { @MainActor in
                        guard let self, self.sharedPreparationID == id else { return }
                        self.sharedDownloadPlan = plan
                    }
                }
                storagePhase = .reopening
                generation = try await downloadRecovery.prepare(protectedStorageAvailable: true, resuming: true)
            }
            if services == nil {
                services = AppContainer.live(storage: generation.storage, sessions: sessions,
                    availableDownloadSites: { [sessions] account in await sessions.availableDownloadSites(account: account) },
                    archiveImageValidator: { try DownloadImageValidation.validate($0) })
            }
            guard let services, let storage = services.storage, storage === generation.storage else { throw AppError.invalidInput }
            try await restored
            let snapshot = try await sessions.snapshot()
            let layout = storage.layout
            let lease = storage.lease
            try lease.check()
            try Task.checkCancellation()
            async let verification = verifyRestoredAccount(snapshot)
            if readerPipeline == nil {
                readerPipeline = ImagePipeline(resolver: services.images, sessions: sessions, cacheRoot: layout.readerImages,
                    local: StoredReaderFiles(database: services.database, root: layout.downloads, storageLease: lease, publicRoot: storage.publicDownloads),
                    displayDownloads: BackgroundDownloads.shared.displayDownloads, storageLease: lease)
            }
            if downloads == nil, let pipeline=readerPipeline {
                let sites = Dictionary(uniqueKeysWithValues: [Site.eh, .ex].map {
                    ($0, NativeDownloadSite(site: $0, manager: sessions, policy: services.client.classifier.policy))
                })
                let dispatchGate = DownloadDispatchGate(storageLease: lease, accountWide: true)
                let background = BackgroundDownloads.shared
                let originalPolicy = NetworkPolicy(mediaHosts: ImagePipeline.productionPolicy.mediaHosts, allowHathReaderImages: true, allowOriginalImageRequests: true)
                let coordinator = DownloadCoordinator(database: services.database, repository: services.galleries, sessions: sessions,
                    root: layout.downloads, validate: { try DownloadImageValidation.validate($0) },
                    load: { document, index in try await pipeline.load(document: document, index: index) },
                    reload: { document, index in try await pipeline.load(document: document, index: index, bypassCache: true) },
                    backgroundLoad: { ticket, document, index in
                        guard let site = sites[document.scope.storage.site] else { throw AppError.scopeMismatch }
                        return try await background.load(ticket: ticket, document: document, index: index,
                            resolver: site.images, sessions: site.sessions, gate: dispatchGate, lease: lease, receipts: generation.receipts, reason: .initial)
                    }, backgroundReload: { ticket, document, index, reason in
                        guard let site = sites[document.scope.storage.site] else { throw AppError.scopeMismatch }
                        return try await background.load(ticket: ticket, document: document, index: index,
                            resolver: site.images, sessions: site.sessions, gate: dispatchGate, lease: lease, receipts: generation.receipts, reason: reason)
                    }, backgroundAck: { ticket in background.acknowledge(ticket, lease: lease) }, imageBlocks: storage.imageBlocks,dispatchGate:dispatchGate, originalLoad: { ticket, document, index in
                        let transferID = UUID()
                        TransferProgress.shared.begin(id: transferID.uuidString, owner: .download(ticket.storage, ticket.jobID))
                        defer { TransferProgress.shared.finish(id: transferID.uuidString) }
                        guard let site = sites[document.scope.storage.site] else { throw AppError.scopeMismatch }
                        let transport = OriginalImageTransport(network: originalPolicy, credentials: site.sessions, submit: { scope, start in
                            try await dispatchGate.submit(scope: scope, ticket: ticket, operation: start)
                        })
                        let originals = OriginalImageDownloadService(client: site.client, sessions: site.sessions, transport: transport)
                        return try await originals.load(document: document, index: index, transferID: transferID) {
                            guard await dispatchGate.permits(document.scope, ticket: ticket) else { throw AppError.staleSession }
                        }
                    }, archiveOperations: services.archiveOperations, displayDownloads: background.displayDownloads,
                    storageLease: lease, publicRoot: storage.publicDownloads, receiptReceiver: generation.receipts,
                    continuationScheduler: NativeDownloadContinuation.scheduler, siteContexts: sites.mapValues(\.context))
                await coordinator.connectArchiveExecution()
                downloads = coordinator
            }
            if !bootstrapped {
                LocalRulesCatalog.shared.use(storage)
                TranslationSettingsModel.shared.use(storage)
                async let rules: Void = LocalRulesCatalog.shared.load(snapshot.state.scope.storage.accountID)
                // Category badges need the installed dictionary before the first list frame.
                await TranslationSettingsModel.shared.prepare()
                await rules
                try Task.checkCancellation()
                try storage.lease.check()
            }
            if sources == nil {
                sources = LibrarySourcesViewModel(repository: services.galleries, preferences: LibrarySourcePreferences(),
                    filterPreferences: SearchFilterPreferences(domain: .library), hasActiveTagRules: { account in
                        LocalRuleEvaluator.requiresCompleteTags(LocalRulesCatalog.shared.rules(account), account: account)
                    }, previewAllowed: { rows, account in
                        let catalog = LocalRulesCatalog.shared
                        guard let rules = catalog.snapshots[account], catalog.errors[account] == nil,
                              !catalog.busy.contains(account) else { return false }
                        let hidden = LocalRuleEvaluator.hiddenKeys(in: rows, rules: rules, account: account)
                        return rows.contains { !hidden.contains($0.reference.key) }
                    }, galleryTitleStyle: { PreferencesStore.shared.value.galleryTitleStyle })
            }
            if search == nil {
                search = SearchViewModel(repository: services.galleries, preferences: SearchFilterPreferences(),
                    galleryTitleStyle: { PreferencesStore.shared.value.galleryTitleStyle })
            }
            await applyDownloadConcurrency()
            // Publish only the settled scope. An intermediate restored scope lets a
            // cold-start tap push a folder which verification immediately invalidates.
            let check = try await verification
            let settled = try await sessions.snapshot()
            try Task.checkCancellation()
            try lease.check()
            guard services.storage === generation.storage, !profileSwitching else { throw CancellationError() }
            apply(settled)
            if check == .failed, preparationError == nil {
                preparationError = "暂时无法验证账号，请检查网络后重试。也可在设置中打开当前账号。"
            }
            // A failed online check must still publish the current local owner,
            // while a storage/snapshot failure must never expose the old scope.
            bootstrapped = true
            sharedPreparationID = nil
            sharedDownloadPlan = nil
            storagePhase = .running
            preparing = false
            observe()
            if check == .renew, settled.state.scope == snapshot.state.scope, preparationError == nil {
                renewInBackground(settled, storage: storage)
            }
            Task { await AppLog.shared.record(.libraryOpened) }
            Task(priority: .utility) { await applyCachePreferences() }
            if preparationError == nil { await loadSources() }
        } catch StorageMaintenanceError.maintenance {
            await showStorageMaintenance()
            preparing = false
        } catch DownloadStorageMigrationError.insufficientSpace {
            preparing = false
            storagePhase = .reopenFailed("剩余空间不足。释放空间后可以继续准备共享下载目录。")
        } catch DownloadStorageMigrationError.destinationExists, DownloadStorageMigrationError.mediaChanged {
            preparing = false
            storagePhase = .reopenFailed("共享下载目录正在变化。请等待文件 App 完成当前操作后重试。")
        } catch DownloadStorageMigrationError.invalidMedia {
            preparing = false
            storagePhase = .reopenFailed("部分原下载文件未通过校验。原件已保留，请核对后重试。")
        } catch StorageMaintenanceError.downloadRootUnavailable, StorageMaintenanceError.sharedDownloadsNeedPreparation {
            preparing = false
            Task { await AppLog.shared.record(.libraryOpenFailed, fields: [.failureKind: .label("downloadRootUnavailable")]) }
            storagePhase = .reopenFailed("暂时无法准备共享下载目录。请确认设备已解锁后重试。")
        } catch StorageMaintenanceError.missingOrInvalidStore {
            preparing = false
            Task { await AppLog.shared.record(.libraryOpenFailed, fields: [.failureKind: .label("missingOrInvalidStore")]) }
            storagePhase = .reopenFailed("已登记的资料库或下载目录不可用，请恢复后重试。")
        } catch StorageMaintenanceError.invalidControl {
            preparing = false
            Task { await AppLog.shared.record(.libraryOpenFailed, fields: [.failureKind: .label("invalidControl")]) }
            storagePhase = .reopenFailed("存储控制记录无法读取，请恢复后重试。")
        } catch is CancellationError {
            preparing = false
            if resuming || storagePhase == .preparingSharedDownloads || storagePhase == .reopening {
                storagePhase = .reopenFailed("准备共享下载目录已中断，可以继续。")
            }
        } catch {
            bootstrapped = false; state = nil; downloadScope = nil; exAvailable = false; preparing = false
            Task { await AppLog.shared.record(.libraryOpenFailed) }
            if resuming || storagePhase == .preparingSharedDownloads || storagePhase == .reopening {
                storagePhase = .reopenFailed("本机资料库尚未重开，请确认资料与设备解锁状态后重试。")
            }
            preparationError = services == nil
                ? "暂时无法打开本机资料库。请解锁设备并确认剩余空间后重试。"
                : "暂时无法准备在线会话，请检查网络或解锁后重试。账号设置和离线示例仍可使用。"
            observe()
        }
    }
    private func observe() {
        guard listener == nil else { return }
        listener = Task { [weak self, sessions] in
            for await _ in await sessions.changes() {
                guard !Task.isCancelled else { break }
                guard let self, self.storagePhase == .running, !self.preparing, !self.profileSwitching else { continue }
                do {
                    let snapshot = try await sessions.snapshot()
                    guard self.storagePhase == .running, !self.preparing, !self.profileSwitching else { continue }
                    let changedScope = snapshot.state.scope != self.state?.scope
                    let changedAuthentication = self.sources?.authenticated != (snapshot.status == .authenticated)
                    self.apply(snapshot)
                    if (changedScope || changedAuthentication), self.preparationError == nil {
                        self.loading?.cancel()
                        self.loading = Task { await self.loadSources() }
                    }
                } catch {
                    self.loading?.cancel(); self.sources?.reset(); self.search?.resetForScopeChange(); self.state = nil
                    self.downloadScope = nil; self.exAvailable = false
                    self.preparationError = "安全存储暂不可用，请解锁后重试。"
                }
            }
        }
    }
    private func apply(_ snapshot: SessionSnapshot) {
        let changedScope = state?.scope != snapshot.state.scope
        if changedScope { loading?.cancel(); sources?.reset(); search?.resetForScopeChange() }
        state = snapshot.state
        localOnly = snapshot.localOnly
        exAvailable = snapshot.ehAuthenticated && snapshot.siteAccess?.ex == .verified && !snapshot.localOnly
        let guestAccess = snapshot.activeProfile == nil && [.guest, .needsVerification].contains(snapshot.status)
        downloadScope = snapshot.state.permitsNetwork && (guestAccess || snapshot.ehAuthenticated) ? snapshot.downloadScope : nil
        if snapshot.localOnly {
            sources?.reset();search?.resetForScopeChange()
            preparationError=nil
        } else if [.expired, .rejected, .exDenied, .storageUnavailable].contains(snapshot.status) {
            sources?.reset(); search?.resetForScopeChange()
            preparationError = "请在「设置 → 当前账号」验证会话或重新登录。"
            offersAccountVerification = snapshot.activeProfile != nil && snapshot.cookieCount > 0 &&
                (snapshot.status == .expired || snapshot.status == .rejected)
        } else if snapshot.state.scope.storage.site == .ex && snapshot.status != .authenticated {
            sources?.reset(); search?.resetForScopeChange()
            preparationError = "EX 尚未验证，请在「设置 → 当前账号」查看访问状态。"
        } else {
            sources?.activate(scope: snapshot.state.scope, authenticated: snapshot.status == .authenticated)
            search?.activate(scope: snapshot.state.scope)
            preparationError = nil
        }
    }
    func loadSources() async {
        guard canRequestNetwork, let scope = state?.scope else { return }
        if case .toplist? = sources?.selected {
            await LocalRulesCatalog.shared.load(scope.storage.accountID)
            guard !Task.isCancelled, canRequestNetwork, state?.scope == scope else { return }
        }
        try? await sources?.load(scope: scope)
    }
    func refresh() async {
        guard !Task.isCancelled, !localOnly, !profileSwitching else { return }
        if bootstrapped, preparationError == nil, !preparing, let scope = state?.scope,
           sources?.activeScope == scope {
            // User refresh belongs to the visible root; cancellation must reach
            // its feed rather than creating app-owned startup work.
            guard sources?.requiresLogin != true else { return }
            try? await sources?.refresh(scope: scope)
        } else {
            // Infrastructure preparation still joins the existing R15 startup.
            await startup.run { await self.prepare() }
        }
    }
    func suspendLibraryRequests() {
        guard bootstrapped, !preparing, !profileSwitching else { return }
        sources?.current.suspend()
    }
    func suspendForProfileSwitch() async {
        renewal?.cancel(); renewal = nil
        profileSwitching=true;preparing=true;loading?.cancel()
        downloadScope = nil
        sources?.reset();search?.resetForScopeChange()
        await downloads?.activate(scope:nil,foreground:false)
        await readerPipeline?.cancelPendingRequests()
        await previews.clearCache()
    }
    func finishProfileSwitch(_ snapshot:SessionSnapshot) async {
        loading?.cancel();sources?.reset();search?.resetForScopeChange()
        profileNavigationGeneration=UUID();apply(snapshot)
        preparing=false;profileSwitching=false
        if preparationError==nil {loading=Task{await self.loadSources()}}
    }
    func failProfileSwitchStorage() {
        loading?.cancel();sources?.reset();search?.resetForScopeChange();state=nil
        profileNavigationGeneration=UUID();profileSwitching=false;preparing=false;localOnly=false
        downloadScope = nil; exAvailable = false
        preparationError = "安全存储暂时无法确认，请在设备解锁后重试。"
    }
    func selectBrowsingSite(_ site: Site) async throws {
        guard !preparing, !profileSwitching, state != nil else { throw AppError.staleSession }
        try await sessions.selectBrowsingSite(site)
    }

}

struct OnlineLibraryView: View {
    @ObservedObject var model: OnlineLibraryModel
    @ObservedObject var tabActions: LibraryTabActions
    let navigation: NativeNavigationModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.appAccent) private var accent
    @ObservedObject private var privacy = PrivacyController.shared
    @State private var refreshTask: Task<Void, Never>?
    @State private var refreshID = UUID()
    @State private var visible = false
    @State private var rootID = UUID()
    @StateObject private var mainScroll = LibraryRootListActions()
    @State private var refreshScope: SessionScope?
    @State private var refreshSource: LibrarySourceSelection?
    @State private var filterSheet: SearchFilterSheetContext?
    @State private var pendingFilters: PendingLibraryFilters?

    private struct PendingLibraryFilters {
        let id: UUID
        let scope: SessionScope
        let sources: LibrarySourcesViewModel
    }

    private struct RefreshAnnouncement {
        let ticket: UUID
        let scope: SessionScope?
        let source: LibrarySourceSelection?
    }
    @State private var refreshAnnouncement: RefreshAnnouncement?
    var body: some View {
        Group {
            if model.localOnly && !model.profileSwitching {
                LocalOnlyContentView()
            } else if let error = model.preparationError {
                NativeStateView(title: "暂时无法浏览", message: error, symbol: "person.crop.circle.badge.exclamationmark",
                    actionTitle: model.offersAccountVerification ? "重新验证" : "重试",
                    action: { Task { await refresh() } })
            } else if let sources = model.sources, let scope = model.state?.scope {
                LibrarySourceContent(model: model, sources: sources, scope: scope, mainScroll: mainScroll,
                    refreshFeedbackEnabled: visible && phase == .active && !privacy.locked, refresh: refresh,
                    sourceWillChange: { stopRefresh(); tabActions.invalidate() })
            } else { Color.clear }
        }
        .overlay {
            if !model.localOnly, model.preparationError == nil,
               model.state == nil || model.feed?.initialLoading == true {
                StartupActivity()
            }
        }
        .navigationTitle("资料库")
        .navigationBarTitleDisplayMode(.large)
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            if let scope = model.state?.scope, model.services != nil {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink(value: OnlineRoute.history(scope)) { Label("阅读历史", systemImage: "clock") }
                    libraryFiltersButton
                }
            }
        }
        .sheet(item: $filterSheet, onDismiss: libraryFiltersDismissed) { sheet in
            SearchFilterSheet(context: sheet, preferencesMessage: model.sources?.filterPreferencesMessage,
                purpose: .library, onApply: stageLibraryFilters)
        }
        .accessibilityAction(named: Text("刷新当前资料库")) {
            guard phase == .active, !privacy.locked, model.canRequestNetwork, model.sources?.requiresLogin != true else { return }
            Task { await refreshFromTop() }
        }
        .onAppear { visible = true; tabActions.rootAppeared(id: rootID, scroll: mainScroll) }
        .task {
            // Leaving a root mid-load preserves its source. Resume only an unfinished first page.
            guard let scope = model.state?.scope, isCurrentLibraryRoot(scope: scope),
                  model.feed?.initialError == nil else { return }
            await model.loadSources()
        }
        .onDisappear {
            visible = false
            let ownedRoot = tabActions.rootDisappeared(id: rootID)
            stopRefresh()
            if ownedRoot { model.suspendLibraryRequests() }
        }
        .onChange(of: phase) { _, value in
            if value != .active { stopRefresh(); if visible { model.suspendLibraryRequests() } }
        }
        .onChange(of: privacy.locked) { _, locked in
            if locked { stopRefresh(); if visible { model.suspendLibraryRequests() } }
        }
        .onChange(of: model.state?.scope) { _, _ in
            filterSheet = nil
            pendingFilters = nil
            stopObsoleteRefresh()
        }
        .onChange(of: model.sources?.selected) { _, source in
            if source?.supportsLibraryFilters != true { filterSheet = nil }
            stopObsoleteRefresh()
        }
        .onChange(of: tabActions.request) { _, request in
            guard let request else { return }
            defer { tabActions.acknowledge(request) }
            guard accepts(request) else { return }
            if request.kind == .refresh {
                Task { await refreshFromTop(matching: request) }
            } else {
                mainScroll.perform(.scrollToTop)
            }
        }
        .onChange(of: model.feed?.refreshing) { old, new in
            guard visible, phase == .active, !privacy.locked, UIAccessibility.isVoiceOverRunning else { return }
            if new == true {
                refreshAnnouncement = RefreshAnnouncement(ticket: refreshID,
                    scope: model.state?.scope, source: model.sources?.selected)
                UIAccessibility.post(notification: .announcement, argument: "正在刷新当前资料库")
            } else if old == true {
                defer { refreshAnnouncement = nil }
                guard let announcement = refreshAnnouncement, announcement.ticket == refreshID,
                      announcement.scope == model.state?.scope,
                      announcement.source == model.sources?.selected,
                      model.feed?.refreshError != nil else { return }
                UIAccessibility.post(notification: .announcement, argument: "资料库刷新失败，原有列表已保留。")
            }
        }
    }
    private func isCurrentLibraryRoot(scope: SessionScope) -> Bool {
        phase == .active && !privacy.locked && model.canRequestNetwork &&
            model.state?.scope == scope && model.sources?.activeScope == scope &&
            navigation.selectedTab == 0 && navigation.paths[0].isEmpty && navigation.reader == nil
    }

    private var libraryFiltersButton: some View {
        let enabled = canEditLibraryFilters
        let count = enabled ? model.sources?.appliedFilters.activeCount ?? 0 : 0
        let symbol = count > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease"
        return Button("资料库筛选", systemImage: symbol, action: presentLibraryFilters)
            .tint(count > 0 ? accent.resolvedTint : nil)
            .accessibilityValue(enabled ? Text("\(count) 项") : Text(""))
            .disabled(!enabled)
    }

    private var canEditLibraryFilters: Bool {
        model.canRequestNetwork && model.sources?.selected.supportsLibraryFilters == true
    }

    private func presentLibraryFilters() {
        guard filterSheet == nil, pendingFilters == nil, canEditLibraryFilters,
              let sources = model.sources, let scope = model.state?.scope,
              sources.activeScope == scope,
              let draft = try? SearchFilterDraft(query: sources.appliedFilters.query(terms: "")) else { return }
        filterSheet = SearchFilterSheetContext(scope: scope, draft: draft)
    }

    private func stageLibraryFilters(_ draft: SearchFilterDraft, scope: SessionScope) throws {
        guard isCurrentLibraryRoot(scope: scope), let sources = model.sources else {
            throw AppError.scopeMismatch
        }
        if let id = try sources.stageFilters(draft, scope: scope) {
            pendingFilters = PendingLibraryFilters(id: id, scope: scope, sources: sources)
        }
    }

    private func libraryFiltersDismissed() {
        defer {
            if let scope = model.state?.scope, isCurrentLibraryRoot(scope: scope) {
                mainScroll.restoreNavigationScroll()
            }
        }
        guard let request = pendingFilters else { return }
        pendingFilters = nil
        let (scope, sources) = (request.scope, request.sources)
        guard model.state?.scope == scope, model.sources === sources,
              (try? sources.applyStagedFilters(request.id, scope: scope)) == true else { return }

        stopRefresh()
        tabActions.invalidate()
        Task {
            guard isCurrentLibraryRoot(scope: scope), model.sources === sources,
                  sources.selected.supportsLibraryFilters else { return }
            try? await sources.load(scope: scope)
        }
    }

    private func accepts(_ request: LibraryTabRequest) -> Bool {
        visible && phase == .active && !privacy.locked && !LibraryTabActions.hasPresentedModal &&
            tabActions.isCurrent(request) &&
            request.rootID == rootID && request.scope == model.state?.scope &&
            request.source == model.sources?.selected &&
            request.navigationGeneration == model.profileNavigationGeneration &&
            model.canRequestNetwork && model.sources?.requiresLogin != true
    }
    private func refreshFromTop(matching request: LibraryTabRequest? = nil) async {
        guard visible, phase == .active, !privacy.locked, !LibraryTabActions.hasPresentedModal,
              !model.localOnly, !model.profileSwitching else { return }
        if let request, !accepts(request) { return }
        if model.preparationError != nil || model.services == nil || model.sources == nil {
            await refresh(matching: request)
            return
        }
        guard model.canRequestNetwork, model.sources?.requiresLogin != true,
              refreshTask == nil, model.feed?.refreshing != true, model.feed?.initialLoading != true else { return }
        let scope = model.state?.scope, source = model.sources?.selected
        let navigation = model.profileNavigationGeneration
        let isCurrent: @MainActor () -> Bool = {
            visible && phase == .active && !privacy.locked &&
                !LibraryTabActions.hasPresentedModal && model.canRequestNetwork &&
                model.sources?.requiresLogin != true && model.state?.scope == scope &&
                model.sources?.selected == source && model.profileNavigationGeneration == navigation &&
                refreshTask == nil && model.feed?.refreshing != true && model.feed?.initialLoading != true &&
                (request.map { accepts($0) } ?? true)
        }
        if mainScroll.isAvailable {
            mainScroll.perform(.refresh, while: isCurrent)
        } else if model.feed?.hasLoaded != true, isCurrent() {
            // Infrastructure/error pages have no List control. Keep their
            // existing preparation/retry path and central first-load feedback.
            await refresh(matching: request)
        }
    }
    private func refresh() async { await refresh(matching: nil) }
    private func refresh(matching request: LibraryTabRequest?) async {
        guard visible, phase == .active, !privacy.locked else { return }
        if let request, !accepts(request) { return }
        if let refreshTask { await refreshTask.value; return }
        let scope = model.state?.scope, source = model.sources?.selected
        let ticket = UUID(); refreshID = ticket
        refreshScope = scope; refreshSource = source
        let task = Task {
            if let request, !accepts(request) { return }
            guard !Task.isCancelled, model.state?.scope == scope,
                  model.sources?.selected == source else { return }
            await model.refresh()
        }
        refreshTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if refreshID == ticket { refreshTask = nil }
    }
    private func stopObsoleteRefresh() {
        mainScroll.cancelObsoleteSource()
        if refreshTask != nil && (refreshScope != model.state?.scope || refreshSource != model.sources?.selected) {
            cancelBusinessRefresh()
        }
    }
    private func stopRefresh() {
        mainScroll.cancel()
        cancelBusinessRefresh()
    }
    private func cancelBusinessRefresh() {
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        refreshAnnouncement = nil
    }
}

extension ScrollGeometry {
    var isNearGalleryListEnd: Bool {
        contentOffset.y > 0 && contentOffset.y + containerSize.height >= contentSize.height - 600
    }
}

struct OnlineFeedView: View {
    @ObservedObject private var preferences = PreferencesStore.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var displayedPresentation: GalleryFeedPresentation?
    @State private var ownedViewport = GalleryFeedViewport()
    private var galleryViewport: GalleryFeedViewport { searchViewport ?? ownedViewport }

    private var preferredPresentation: GalleryFeedPresentation {
        GalleryFeedPresentation(layout: preferences.value.galleryListLayout, compact: verticalSizeClass == .compact)
    }

    private var presentation: GalleryFeedPresentation { displayedPresentation ?? preferredPresentation }

    @State private var galleryDownloads = GalleryDownloadListState()
    @ObservedObject private var rules = LocalRulesCatalog.shared
    @State private var hiddenBudget = HiddenPageBudget()
    @State private var budgetContext: RequestContext?
    @State private var knownRuleTags = LibraryRuleTags()
    private var ruleAccount: AccountID? {
        (libraryScope ?? feed.context?.scope)?.storage.accountID
    }
    private var waitsForRules: Bool {
        guard libraryScope != nil, let account = ruleAccount else { return false }
        return rules.snapshots[account] == nil || (requiresRankingRuleTags && !feed.loadedRankingRuleTags)
    }
    private var hiddenKeys: Set<GalleryKey> {
        guard let account = ruleAccount else { return [] }
        return LocalRuleEvaluator.hiddenKeys(in: feed.items, rules: rules.rules(account),
            account: account, completeTags: knownRuleTags.tags(for: feed.context))
    }
    private struct HiddenLoadID: Equatable {
        let context: RequestContext?
        let pages: Int
        let versions: String
        let allHidden: Bool
        let enabled: Bool
    }
    @Environment(\.nativeMainScroll) private var pageScroll
    @State private var searchListID = UUID()
    @State private var pullRefreshing = false
    @State private var nearEnd = false
    @State private var automaticPagination = AutomaticPagination()
    @State private var pageEntrancePlayer = PageEntrancePlayer()
    @State private var userScrolled = false
    @Environment(\.openGallery) private var openGallery
    @Namespace private var detailNamespace
    let feed: LibraryViewModel
    let site: Site
    let previews: PreviewImageLoader
    let downloadLibrary: DownloadLibraryRepository?
    let refresh: () async -> Void
    var libraryActions: LibraryRootListActions?
    var ownsSource: @MainActor () -> Bool = { false }
    var refreshFeedbackEnabled = true
    var libraryScope: SessionScope?
    var requiresRankingRuleTags = false
    var loadMore: ((PaginationTrigger) async -> Void)? = nil
    var emptyTitle = "暂无内容"
    var emptyMessage = "网站返回了空列表，可稍后刷新。"
    var resultLabel: String? = nil
    var onResultTap: (() -> Void)? = nil
    var onResultDrag: (() -> Void)? = nil
    var searchViewport: GalleryFeedViewport? = nil
    var restoreBookmark: QuickSearchBookmark? = nil
    var finishBookmark: ((Bool) -> Void)? = nil
    private struct BookmarkRequest: Equatable {
        let entry: QuickSearchBookmark
        let queryID: UUID
    }
    var body: some View {
        let hidden = hiddenKeys
        let lastPageHidden = !feed.lastPageKeys.isEmpty && feed.lastPageKeys.isSubset(of: hidden)
        let accountRules = ruleAccount.map { rules.rules($0) } ?? []
        let visibleItems = (waitsForRules || feed.needsJapaneseTitles)
            ? [] : feed.items.filter { !hidden.contains($0.reference.key) }
        let rowStatuses = galleryDownloads.rowStatuses(scope: feed.context?.scope)
        Group {
            if let libraryActions {
                let rows = libraryRows(items: visibleItems, lastPageHidden: lastPageHidden)
                GeometryReader { geometry in
                    LibraryFeedTable(actions: libraryActions, safeAreaInsets: geometry.safeAreaInsets,
                        rows: rows, presentation: presentation, galleryViewport: galleryViewport,
                        feed: feed, currentRows: currentLibraryRows,
                        ownsSource: ownsSource, enabled: refreshFeedbackEnabled,
                        canRefresh: { !feed.initialLoading && !feed.refreshing },
                        refresh: { await refresh() }, render: { AnyView(libraryRow($0)) },
                        didDrag: { atEnd in nearEnd = atEnd; userScrolled = true; autoLoadNext() },
                        nearEndChanged: { value in nearEnd = value; if value { autoLoadNext() } })
                        .ignoresSafeArea(.container, edges: .vertical)
                }
            } else if resultLabel != nil, feed.hasLoaded, feed.items.isEmpty,
                      !feed.initialLoading, feed.initialError == nil {
                VStack(spacing: 0) {
                    if let resultLabel {
                        Text(resultLabel).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    ContentUnavailableView(emptyTitle, systemImage: "magnifyingglass",
                        description: Text(emptyMessage))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                ScrollViewReader { proxy in
                    let first = firstSearchRow
                    searchList(visibleItems: visibleItems, hidden: hidden, lastPageHidden: lastPageHidden, first: first, rowStatuses: rowStatuses)
                        .task(id: pendingBookmark) {
                            guard let request = pendingBookmark, !Task.isCancelled else { return }
                            await Task.yield()
                            guard !Task.isCancelled, request == pendingBookmark, !userScrolled else { return }
                            let key = GalleryKey(site: request.entry.site, galleryID: request.entry.gid)
                            let found = visibleItems.contains { $0.reference.key == key }
                            if found {
                                galleryViewport.seek(key, in: presentation)
                                restoreSearchGallery(with: proxy, presentation: presentation)
                            }
                            finishBookmark?(found)
                        }
                        .onAppear { registerSearchStart(first, with: proxy) }
                        .onChange(of: first) { _, next in registerSearchStart(next, with: proxy) }
                        .task(id: presentation) { restoreSearchGallery(with: proxy, presentation: presentation) }
                        .onAppear { restoreSearchGallery(with: proxy, presentation: presentation) }
                        .background {
                            GalleryReturnAppearance { galleryViewport.resumeDetailReturn(in: presentation) }
                                .frame(width: 0, height: 0)
                        }
                        .onDisappear { pageScroll?.removeSearchStart(owner: searchListID) }
                }
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .overlay {
            if libraryActions == nil && (feed.initialLoading || (feed.refreshing && !pullRefreshing)) {
                ProgressView().allowsHitTesting(false)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .scrollDismissesKeyboard(.immediately)
        .onChange(of: preferredPresentation, initial: true) { _, next in
            if let displayedPresentation, displayedPresentation != next {
                pageEntrancePlayer.discard(feed.pageEntrance)
                galleryViewport.capture(from: displayedPresentation, to: next)
                userScrolled = false
                nearEnd = false
            }
            displayedPresentation = next
        }
        .onChange(of: feed.context) {
            userScrolled = false
            nearEnd = false
            knownRuleTags = LibraryRuleTags()
            galleryViewport.clear()
        }
        .onChange(of: accountRules) {
            hiddenBudget.reset()
            pageEntrancePlayer.discard(feed.pageEntrance)
        }
        .onAppear { pageEntrancePlayer.discard(feed.pageEntrance) }
        .onDisappear {
            automaticPagination.cancelPending()
            pageEntrancePlayer.discard(feed.pageEntrance)
        }
        .onChange(of: preferences.value.automaticallyLoadsNextPage) { _, enabled in
            if enabled { autoLoadNext() }
            else { automaticPagination.cancelPending() }
        }
        .observeGalleryDownloads(galleryDownloads, repository: downloadLibrary, scope: feed.context?.scope,
            galleryIDs: Set(visibleItems.map { $0.reference.key.galleryID }))
        .task(id: ruleAccount) {
            if let account = ruleAccount { await rules.load(account) }
        }
        .task(id: HiddenLoadID(context: feed.context, pages: feed.pagesLoaded,
            versions: accountRules.map { $0.id.uuidString + String($0.version) }.joined(),
            allHidden: lastPageHidden, enabled: preferences.value.automaticallyLoadsNextPage)) {
            if budgetContext != feed.context { hiddenBudget.reset(); budgetContext = feed.context }
            if !lastPageHidden { hiddenBudget.reset() }
            if lastPageHidden { scheduleAutomaticPage(allHidden: true) }
        }
    }
    private var pendingBookmark: BookmarkRequest? {
        guard let restoreBookmark, let context = feed.context, context.scope.storage.site == restoreBookmark.site,
              feed.hasLoaded, !feed.initialLoading, !feed.refreshing, !waitsForRules, !feed.needsJapaneseTitles,
              feed.initialError == nil, feed.refreshError == nil else { return nil }
        return BookmarkRequest(entry: restoreBookmark, queryID: context.queryID)
    }

    private enum SearchRow: Hashable { case initialError, empty, refreshError, summary, mosaic }
    private var firstSearchRow: SearchRow {
        if feed.items.isEmpty, feed.initialError != nil { return .initialError }
        if feed.items.isEmpty, feed.hasLoaded, !feed.initialLoading { return .empty }
        if feed.refreshError != nil { return .refreshError }
        return .summary
    }

    private func registerSearchStart(_ first: SearchRow, with proxy: ScrollViewProxy) {
        pageScroll?.registerSearchStart(owner: searchListID) { animated in
            if animated {
                withAnimation(.easeOut(duration: 0.28)) { proxy.scrollTo(first, anchor: .top) }
            } else {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo(first, anchor: .top) }
            }
        }
    }

    private func restoreSearchGallery(with proxy: ScrollViewProxy, presentation: GalleryFeedPresentation) {
        guard let gallery = galleryViewport.keyToRestore(in: presentation),
              !galleryViewport.alignIfReady(in: presentation) else { return }
        if presentation == .list {
            proxy.scrollTo(gallery, anchor: .top)
        } else {
            proxy.scrollTo(SearchRow.mosaic, anchor: .top)
        }
    }

    private func searchList(visibleItems: [GallerySummary], hidden: Set<GalleryKey>,
        lastPageHidden: Bool, first: SearchRow, rowStatuses: [GalleryID: GalleryDownloadStatus]) -> some View {
        let mainScroll = pageScroll
        let batch = feed.pageEntrance
        let visibleInBatch = batch.map { Set($0.items).subtracting(hidden) }
        return List {
            if let error = feed.initialError, feed.items.isEmpty {
                initialErrorRow(error)
                    .background { if let mainScroll { NativeScrollAnchor(scroll: mainScroll, isSearchStart: first == .initialError) } }
                    .id(SearchRow.initialError)
            } else if feed.hasLoaded && feed.items.isEmpty && !feed.initialLoading {
                ContentUnavailableView(emptyTitle, systemImage: "magnifyingglass", description: Text(emptyMessage))
                    .background { if let mainScroll { NativeScrollAnchor(scroll: mainScroll, isSearchStart: first == .empty) } }
                    .id(SearchRow.empty)
            }
            if let error = feed.refreshError {
                refreshErrorRow(error, busy: feed.refreshing)
                    .background { if let mainScroll { NativeScrollAnchor(scroll: mainScroll, isSearchStart: first == .refreshError) } }
                    .id(SearchRow.refreshError)
            }
            if galleryDownloads.isUnavailable(scope: feed.context?.scope) {
                GalleryDownloadStatusUnavailable(retry: galleryDownloads.retry)
            }
            if let resultLabel {
                Text(resultLabel).font(.caption).foregroundStyle(.secondary).listRowBackground(Color.clear)
                    .listRowSeparator(.hidden, edges: .all)
                    .background { if let mainScroll { NativeScrollAnchor(scroll: mainScroll, isSearchStart: first == .summary) } }
                    .id(SearchRow.summary)
            }
            if let account = ruleAccount {
                LocalRuleListHeader(account: account)
            }
            if case let .mosaic(style, columns) = presentation, let scope = feed.context?.scope, !visibleItems.isEmpty {
                mosaic(visibleItems, scope: scope, rowStatuses: rowStatuses, style: style, columns: columns)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .background {
                        if let mainScroll { NativeScrollAnchor(scroll: mainScroll) }
                    }
                    .id(SearchRow.mosaic)
            } else {
                ForEach(visibleItems, id: \.reference.key) { summary in
                    if let scope = feed.context?.scope {
                        galleryButton(summary, scope: scope, status: rowStatuses[summary.reference.key.galleryID],
                            entrance: batch?.cue(for: summary.reference.key, visible: visibleInBatch),
                            showsSeparator: summary.reference.key != visibleItems.last?.reference.key)
                            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                            .listRowSeparator(.hidden).listRowBackground(Color.clear)
                            .background {
                                if let mainScroll { NativeScrollAnchor(scroll: mainScroll) }
                            }
                            .id(summary.reference.key)
                    }
                }
            }
            if feed.hasLoaded && !feed.needsJapaneseTitles {
                paginationFooter(paginationRow(lastPageHidden: lastPageHidden)).id("feed-pagination-footer")
                    .background { if let mainScroll { NativeScrollAnchor(scroll: mainScroll) } }
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            pullRefreshing = true
            defer { pullRefreshing = false }
            await refresh()
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.isNearGalleryListEnd
        } action: { _, value in nearEnd = value; if value { autoLoadNext() } }
        .onScrollPhaseChange { _, phase, context in
            if phase == .tracking || phase == .interacting {
                galleryViewport.discardRestore()
                nearEnd = context.geometry.isNearGalleryListEnd
                userScrolled = true; onResultDrag?(); autoLoadNext()
            }
        }
    }

    private func currentLibraryRows() -> [LibraryFeedRow] {
        // A slow response can finish before SwiftUI sends its next representable update.
        let hidden = hiddenKeys
        return libraryRows(items: feed.items.filter { !hidden.contains($0.reference.key) },
            lastPageHidden: !feed.lastPageKeys.isEmpty && feed.lastPageKeys.isSubset(of: hidden))
    }

    private func libraryRows(items: [GallerySummary], lastPageHidden: Bool) -> [LibraryFeedRow] {
        var rows: [LibraryFeedRow] = []
        if let error = feed.initialError, feed.items.isEmpty {
            rows.append(.init(id: .initialError, value: .error(error, busy: feed.refreshing)))
        } else if feed.hasLoaded && feed.items.isEmpty && !feed.initialLoading {
            rows.append(.init(id: .empty, value: .empty))
        }
        if let error = feed.refreshError { rows.append(.init(id: .refreshError, value: .error(error, busy: feed.refreshing))) }
        if feed.needsJapaneseTitles {
            if feed.refreshError == nil { rows.append(.init(id: .titlesLoading, value: .titlesLoading)) }
            return rows
        }
        if waitsForRules && feed.hasLoaded && !feed.items.isEmpty, let account = ruleAccount {
            if let error = rules.errors[account] {
                rows.append(.init(id: .rules, value: .rules(account, error: error)))
            } else if feed.refreshError == nil {
                rows.append(.init(id: .rulesLoading, value: .rulesLoading))
            }
            return rows
        }
        if let account = ruleAccount, let error = rules.errors[account] {
            rows.append(.init(id: .rules, value: .rules(account, error: error)))
        }
        if galleryDownloads.isUnavailable(scope: feed.context?.scope) {
            rows.append(.init(id: .downloadUnavailable, value: .downloadUnavailable))
        }
        if let scope = feed.context?.scope {
            let statuses = galleryDownloads.rowStatuses(scope: scope)
            if case let .mosaic(style, columns) = presentation, !items.isEmpty {
                rows.append(.init(id: .mosaic, value: .mosaic(items, scope, statuses, style, columns: columns)))
            } else {
                let lastGallery = items.last?.reference.key
                rows.append(contentsOf: items.map { summary in
                    let key = summary.reference.key
                    let status = statuses[key.galleryID]
                    return .init(id: .gallery(key), value: .gallery(summary, scope, status, showsSeparator: key != lastGallery))
                })
            }
        }
        if feed.hasLoaded && !feed.showingSnapshot {
            rows.append(.init(id: .footer, value: .footer(paginationRow(lastPageHidden: lastPageHidden))))
        }
        return rows
    }

    @ViewBuilder private func libraryRow(_ row: LibraryFeedRow) -> some View {
        switch row.value {
        case .empty:
            ContentUnavailableView(emptyTitle, systemImage: "magnifyingglass", description: Text(emptyMessage))
        case let .error(error, busy):
            if row.id == .initialError { initialErrorRow(error) }
            else { refreshErrorRow(error, busy: busy).padding() }
        case .rulesLoading:
            GalleryListLoadingStatus(title: "正在读取本地规则…").padding(12)
        case .titlesLoading:
            GalleryListLoadingStatus(title: "正在读取标题…").padding(12)
        case let .rules(account, error):
            VStack(alignment: .leading, spacing: 6) {
                LocalRuleListHeaderContent(error: error, retry: { Task { await rules.load(account, force: true) } })
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8)
        case .downloadUnavailable:
            GalleryDownloadStatusUnavailable(retry: galleryDownloads.retry).padding(.horizontal, 12).padding(.vertical, 8)
        case let .gallery(summary, scope, status, showsSeparator):
            galleryButton(summary, scope: scope, status: status,
                entrance: entranceCue(for: summary.reference.key), showsSeparator: showsSeparator)
                .padding(.horizontal, 12).padding(.vertical, 4)
        case let .mosaic(items, scope, rowStatuses, style, columns):
            mosaic(items, scope: scope, rowStatuses: rowStatuses, style: style, columns: columns)
                .padding(.horizontal, 12).padding(.vertical, 4)
        case let .footer(state):
            paginationFooter(state).padding(.horizontal).padding(.vertical, 8)
        }
    }

    private func retryRefresh() {
        if let libraryActions { libraryActions.perform(.refresh) }
        else { Task { await refresh() } }
    }
    private func initialErrorRow(_ error: AppError) -> some View {
        ContentUnavailableView {
            Label("加载失败", systemImage: "exclamationmark.triangle")
        } description: { Text(onlineListError(error)) } actions: {
            Button {
                retryRefresh()
            } label: {
                Text("重试").appAccentForeground()
            }
        }
    }
    private func refreshErrorRow(_ error: AppError, busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("刷新失败，已保留原有列表。").font(.callout)
            Text(onlineListError(error)).font(.footnote).foregroundStyle(.secondary)
            Button {
                retryRefresh()
            } label: {
                Text("重试刷新").appAccentForeground()
            }.disabled(busy)
        }.accessibilityElement(children: .contain)
    }
    @ViewBuilder private func galleryButton(_ summary: GallerySummary, scope: SessionScope,
                                            status: GalleryDownloadStatus?, entrance: PageEntranceCue?,
                                            showsSeparator: Bool) -> some View {
        let source = DetailTransitionSource(item: .gallery(summary.reference.key), namespace: detailNamespace)
        let row = CompactGalleryRow(summary: summary, previews: previews, scope: scope, downloadStatus: status, detailSource: source)
        if libraryActions != nil {
            GalleryTitleView(summary: summary, scope: scope, titleAndSource: { title, sourceTitles in
                let snapshot = sourceTitles.flatMap { try? summary.withSourceTitles($0) } ?? summary
                galleryButton(snapshot, scope: scope, source: source, status: status,
                    entrance: entrance, showsSeparator: showsSeparator, label: row.label(title: title))
            })
        } else {
            galleryButton(summary, scope: scope, source: source, status: status,
                entrance: entrance, showsSeparator: showsSeparator, label: row)
        }
    }

    private func galleryButton(_ summary: GallerySummary, scope: SessionScope, source: DetailTransitionSource,
                               status: GalleryDownloadStatus?, entrance: PageEntranceCue?,
                               showsSeparator: Bool, label: some View) -> some View {
        Button {
            openGalleryFromFeed(summary, scope: scope, source: source)
        } label: {
            label.modifier(GalleryListRowStyle(showsSeparator: showsSeparator))
        }.buttonStyle(.plain).galleryDownloadAccessibility(status)
            .pageEntrance(entrance, player: pageEntrancePlayer)
            .background {
                GalleryFeedScrollAnchor(viewport: galleryViewport, key: summary.reference.key, presentation: .list)
            }
    }

    private func mosaic(_ items: [GallerySummary], scope: SessionScope, rowStatuses: [GalleryID: GalleryDownloadStatus],
                        style: GalleryMosaicStyle, columns: Int) -> some View {
        let visible = Set(items.map(\.reference.key))
        let batch = feed.pageEntrance
        return GalleryMosaicLayout(style: style, columns: columns) {
            ForEach(items, id: \.reference.key) { summary in
                let source = DetailTransitionSource(item: .gallery(summary.reference.key), namespace: detailNamespace)
                GalleryMosaicTile(summary: summary, scope: scope, previews: previews, style: style, source: source,
                    downloadStatus: rowStatuses[summary.reference.key.galleryID], openDetail: {
                        openGalleryFromFeed(summary, scope: scope, source: source)
                    }, openResolvedDetail: { resolved in
                        openGalleryFromFeed(resolved, scope: scope, source: source)
                    }) { }
                    .pageEntrance(batch?.cue(for: summary.reference.key, visible: visible), player: pageEntrancePlayer)
                    .background {
                        GalleryFeedScrollAnchor(viewport: galleryViewport, key: summary.reference.key,
                            presentation: .mosaic(style, columns: columns))
                    }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func entranceCue(for key: GalleryKey) -> PageEntranceCue? {
        guard let batch = feed.pageEntrance, batch.items.contains(key) else { return nil }
        let visible = Set(batch.items).subtracting(hiddenKeys)
        return batch.cue(for: key, visible: visible)
    }

    private func openGalleryFromFeed(_ summary: GallerySummary, scope: SessionScope, source: DetailTransitionSource) {
        onResultTap?()
        pageEntrancePlayer.discard(feed.pageEntrance)
        openGallery(GalleryDetailRoute(reference: summary.reference, scope: scope, source: source, summary: summary,
            waitsForInitialJapaneseTitle: libraryActions != nil,
            prepareNavigation: { [libraryActions, galleryViewport, presentation] in
                if let libraryActions { libraryActions.prepareNavigation() }
                else { galleryViewport.prepareDetailReturn(in: presentation) }
            }, detailReadback: libraryRuleReadback(scope: scope)))
    }

    private func libraryRuleReadback(scope: SessionScope) -> (@MainActor @Sendable (GalleryDetail) -> Void)? {
        guard let libraryActions, let context = feed.context, context.scope == scope else { return nil }
        return { detail in
            libraryActions.applyRulesAfterDetailReturn {
                let key = detail.summary.reference.key
                guard ownsSource(), feed.context == context,
                      feed.items.contains(where: { $0.reference.key == key }) else { return }
                let account = scope.storage.accountID
                if rules.decision(detail.summary, account: account, tags: detail.tags).hidden {
                    galleryViewport.prepareDetailReturn(in: presentation, excluding: key)
                    galleryViewport.resumeDetailReturn(in: presentation)
                }
                knownRuleTags.record(detail.tags, for: key, context: context)
            }
        }
    }
    private func paginationRow(lastPageHidden: Bool) -> LibraryPaginationRow {
        LibraryPaginationRow(pages: feed.pagesLoaded, items: feed.items.count,
            loading: feed.loadingMore, refreshing: feed.refreshing, needsRefresh: feed.paginationNeedsRefresh,
            hasNext: feed.next != nil, canLoad: feed.canLoadMore, offersContinue: lastPageHidden,
            error: feed.paginationError)
    }

    private func paginationFooter(_ state: LibraryPaginationRow) -> some View {
        VStack(spacing: 8) {
            Text("已加载 \(state.pages) 页 · \(state.items) 项")
                .font(.footnote).foregroundStyle(.secondary)
            ZStack {
                if state.loading {
                    GalleryListLoadingStatus(title: "正在加载更多…")
                } else if state.refreshing {
                    if libraryActions == nil { GalleryListLoadingStatus(title: "正在刷新…") }
                    else { Text("正在刷新…").foregroundStyle(.secondary) }
                } else if state.needsRefresh {
                    Button { retryRefresh() } label: {
                        Text("刷新列表后继续加载").frame(minHeight: 44).contentShape(Rectangle())
                    }
                } else if let error = state.error {
                    Button {
                        if !state.hasNext { retryRefresh() } else { Task { await loadNext() } }
                    } label: {
                        Text(!state.hasNext ? "刷新列表" : "重试加载更多")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(state.refreshing)
                    .accessibilityHint(onlineListError(error))
                } else if state.hasNext {
                    Button {
                        hiddenBudget.reset()
                        Task { await loadNext() }
                    } label: {
                        Text(state.offersContinue ? "继续加载" : "加载更多")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(!state.canLoad)
                } else {
                    Text("已到末页").foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, minHeight: 44)
            Text(state.error.map(onlineListError) ?? " ")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
        }
        .multilineTextAlignment(.center)
        .buttonStyle(.borderless)
    }
    private func autoLoadNext() {
        guard userScrolled, nearEnd else { return }
        scheduleAutomaticPage(allHidden: false)
    }

    private func scheduleAutomaticPage(allHidden: Bool) {
        guard feed.canLoadMore, !feed.needsJapaneseTitles, feed.paginationError == nil, let cursor = feed.next else { return }
        let page = feed.pagesLoaded
        let chargeBudget: (@MainActor () -> Bool)?
        if allHidden { chargeBudget = { hiddenBudget.consume(allHidden: true, hasNext: true) } }
        else { chargeBudget = nil }
        let trigger = PaginationTrigger.automatic(when: {
            guard preferences.value.automaticallyLoadsNextPage,
                  feed.context == cursor.context, feed.pagesLoaded == page, feed.next == cursor,
                  feed.paginationError == nil, !feed.needsJapaneseTitles, !waitsForRules,
                  libraryActions == nil || ownsSource() else { return false }
            let hidden = !feed.lastPageKeys.isEmpty && feed.lastPageKeys.isSubset(of: hiddenKeys)
            if allHidden {
                return hidden && ruleAccount.map { rules.snapshots[$0] != nil } == true
            }
            return userScrolled && nearEnd && !hidden
        }, consumeBudget: chargeBudget)
        automaticPagination.schedule(trigger) { await loadNext(trigger: $0) }
    }

    private func loadNext(trigger: PaginationTrigger = .manual) async {
        if let loadMore { await loadMore(trigger) } else { await feed.loadMore(trigger: trigger) }
    }

}

private func onlineListError(_ error: AppError) -> String {
    switch error {
    case .authenticationRequired, .staleSession: "会话已变化或需要登录，请到账号设置验证后重试。"
    case .accessDenied: "站点暂未允许访问，请检查账号状态后重试。"
    case .unsupportedContent: "当前网站列表布局暂不支持，不能将其作为空列表显示。"
    case .gallerySite(.searchWarning): "网站提示搜索条件无效或范围过大，请调整关键词和筛选后重试。"
    case .gallerySite(.noWatchedTags): "尚未设置关注标签，请先在我的标签中添加关注。"
    case .gallerySite(.browserChallenge): "网站要求完成访问验证，请在浏览器中验证后重试。"
    case .parseMismatch: "未能识别网站列表或分页结构，请重试。"
    case .rateLimited: "请求较频繁，请稍后重试。"
    case .quotaExceeded: "站点配额暂不可用，请稍后重试。"
    default: "网络请求未完成，请检查连接后重试。"
    }
}
