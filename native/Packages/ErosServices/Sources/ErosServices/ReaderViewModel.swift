import Foundation
import Observation
import ErosCore
import ErosPersistence

public enum ReaderDecodeFailure: String, Error, Sendable {
    case source = "R_DECODE_SOURCE"
    case incomplete = "R_DECODE_INCOMPLETE"
    case dimensions = "R_DECODE_DIMENSIONS"
    case pixels = "R_DECODE_PIXELS"
}

@MainActor @Observable
public final class ReaderViewModel {
    public private(set) var index: PageIndex
    public private(set) var count = 0
    public private(set) var bytes: Data?
    public private(set) var contentFingerprint: ImageBlockFingerprint?
    public var contentDigest: String? { contentFingerprint?.digest }
    public private(set) var blockedImage: BlockImageEntry?
    private let imageBlocks: ImageBlockService?
    public private(set) var loading = false
    public private(set) var error: AppError?
    public private(set) var parseFailureCode: String?
    public private(set) var imageFailureCode: String?
    public private(set) var recoveringImage = false
    public private(set) var progressFailed = false
    public var mode: ReadingMode = .leftToRight
    private var shouldDetectWebtoon = false
    private var progressModeOverride: ReadingMode?

    public func configureInitialMode(_ preferred: ReadingMode, detectsWebtoon: Bool, webtoonHint: Bool? = nil) {
        mode = preferred
        progressModeOverride = nil
        shouldDetectWebtoon = detectsWebtoon && webtoonHint == nil
        if detectsWebtoon, webtoonHint == true { applyWebtoonMode() }
    }

    public func selectReadingMode(_ selected: ReadingMode) {
        shouldDetectWebtoon = false
        progressModeOverride = nil
        mode = selected
    }

    private func applyWebtoonMode() {
        guard mode != .vertical else { return }
        progressModeOverride = mode
        mode = .vertical
    }
    public let document: ReaderDocument
    private let pipeline: ImagePipeline
    private let database: SQLiteDatabase
    private let sessions: SessionGuard
    private let sessionProvider: any SessionProvider
    private var revision = UUID()
    private var displayRevision = UUID()
    private var decodedIndex: PageIndex?
    public var isOffline: Bool { pipeline.isOffline }

    public func pageModel(index: PageIndex) -> ReaderViewModel {
        let model = ReaderViewModel(document: document, pipeline: pipeline, database: database,
            sessions: sessionProvider, index: index, imageBlocks: imageBlocks)
        model.count = count
        model.progressModeOverride = progressModeOverride
        return model
    }
    /// Native bitmap cache is scoped to this reader. Recheck session before
    /// accepting a cache hit as displayed content or writing its progress.
    public func restoreDecoded(index: PageIndex, digest: String? = nil,
                               perceptualHash: ImagePerceptualHash? = nil) async -> Bool {
        let ticket = UUID(); revision = ticket; displayRevision = UUID()
        self.index = index; bytes = nil; decodedIndex = nil; contentFingerprint = nil; blockedImage = nil
        error = nil; parseFailureCode = nil; imageFailureCode = nil; loading = false
        do {
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            guard revision == ticket, index.value < count else { return false }
            if let imageBlocks {
                guard let digest else { return false }
                let fingerprint = ImageBlockFingerprint(digest: digest, perceptualHash: perceptualHash)
                let match = try await imageBlocks.match(fingerprint, owner: document.scope.storage.accountID)
                try await sessions.check(document.scope)
                guard revision == ticket else { return false }
                contentFingerprint = fingerprint
                blockedImage = match
            }
            decodedIndex = index; return true
        } catch {
            if revision == ticket { self.error = error as? AppError ?? .cancelled }
            return false
        }
    }
    /// Prepare the catalogue count without fetching an image (vertical resume).
    public func prepare() async {
        let ticket = UUID(); revision = ticket; loading = true; error = nil
        defer { if revision == ticket { loading = false } }
        do {
            try await sessions.check(document.scope)
            let cached = try await database.gallery(galleryID: document.reference.key.galleryID, scope: document.scope.storage)
            let summary = try await prepareSummary(cached)
            try await sessions.check(document.scope)
            guard revision == ticket else { return }
            guard let total = summary.pageCount, index.value < total.value else { throw AppError.invalidInput }
            try await database.saveGallery(summary, scope: document.scope.storage)
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            guard revision == ticket else { return }
            if shouldDetectWebtoon {
                shouldDetectWebtoon = false
                if summary.knownWebtoon == true { applyWebtoonMode() }
            }
            count = total.value
            AppLog.shared.scheduleOperation(area: "reader", phase: "catalogue", outcome: .succeeded, request: ticket)
        } catch {
            AppLog.shared.scheduleOperation(area: "reader", phase: "catalogue",
                outcome: revision == ticket && !Task.isCancelled ? .ended(with: error) : .cancelled, request: ticket)
            if !(error is CancellationError), revision == ticket { self.error = error as? AppError ?? .parseMismatch }
        }
    }
    private func prepareSummary(_ cached: GallerySummary?) async throws -> GallerySummary {
        if !shouldDetectWebtoon || (!isOffline && cached?.knownWebtoon != nil) {
            await document.seed(cached)
            return try await document.prepare()
        }
        // The offline repository reads the exact job's site and stored gallery. For an
        // online open with unknown tags, use the catalogue's single detail request.
        do {
            return try await document.prepare()
        } catch is CancellationError {
            throw CancellationError()
        } catch AppError.cancelled {
            throw AppError.cancelled
        } catch AppError.staleSession {
            throw AppError.staleSession
        } catch {
            guard !isOffline, let cached, cached.reference == document.reference,
                  (cached.pageCount?.value ?? 0) > 0 else { throw error }
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            await document.seed(cached)
            return try await document.prepare()
        }
    }

    public init(document: ReaderDocument, pipeline: ImagePipeline, database: SQLiteDatabase, sessions: any SessionProvider,
                index: PageIndex, imageBlocks: ImageBlockService? = nil) {
        self.imageBlocks = imageBlocks
        self.document = document; self.pipeline = pipeline; self.database = database
        self.sessions = SessionGuard(provider: sessions); self.sessionProvider = sessions; self.index = index
    }
    public func load(index: PageIndex, retry: Bool = false) async {
        let ticket = UUID(); revision = ticket
        self.index = index; decodedIndex = nil; bytes = nil; contentFingerprint = nil; blockedImage = nil; error = nil; parseFailureCode = nil; imageFailureCode = nil; loading = true
        defer { if revision == ticket { loading = false } }
        do {
            try await sessions.check(document.scope)
            // Once prepared, a fixed offline job can read another page without
            // querying and writing the same gallery metadata for each bitmap.
            if !isOffline || count == 0 {
                let cached = try await database.gallery(galleryID: document.reference.key.galleryID, scope: document.scope.storage)
                await document.seed(cached)
                let summary = try await document.prepare()
                try Task.checkCancellation()
                guard revision == ticket else { return }
                count = summary.pageCount!.value
                guard index.value < count else { throw AppError.invalidInput }
                try await database.saveGallery(summary, scope: document.scope.storage)
            }
            guard index.value < count else { throw AppError.invalidInput }
            let data = try await pipeline.load(document: document, index: index, bypassCache: retry)
            try await sessions.check(document.scope)
            guard revision == ticket else { return }
            bytes = data
        } catch is CancellationError {} catch AppError.cancelled {} catch let failure as ReaderAccessFailure {
            if revision == ticket { error = .accessDenied; imageFailureCode = failure.stage.rawValue }
        } catch let failure as ImagePageFailure {
            if revision == ticket { error = .parseMismatch; parseFailureCode = failure.stage.rawValue }
        } catch {
            if revision == ticket { self.error = error as? AppError ?? .unsupportedContent }
        }
    }
    /// Recover a transient response/decode failure once. No retry for cancellation,
    /// session/quota errors or known dimensions outside the decoder's limits.
    public func loadDecoded<Value: Sendable>(index: PageIndex, retry: Bool = false,
        perceptualHash: @Sendable (Value) async -> ImagePerceptualHash? = { _ in nil },
        decode: @Sendable (Data) async throws -> Value) async -> Value? {
        let operation = UUID(); displayRevision = operation; recoveringImage = false
        defer {
            if displayRevision == operation {
                recoveringImage = false
                if Task.isCancelled {
                    AppLog.shared.scheduleOperation(area: "reader", phase: "decodePage", outcome: .cancelled, request: operation)
                } else if let error {
                    let code = (imageFailureCode ?? parseFailureCode).flatMap(AppDiagnosticCode.existingReaderCode)
                        ?? AppDiagnosticCode.readerLoad(error)
                    AppLog.shared.scheduleOperation(area: "reader", phase: "decodePage", outcome: .failed(code), request: operation)
                }
            }
        }
        for attempt in 0...1 {
            guard !Task.isCancelled, displayRevision == operation else { return nil }
            await load(index: index, retry: retry || attempt > 0)
            guard !Task.isCancelled, displayRevision == operation, self.index == index else { return nil }
            if let data = bytes {
                do {
                    let result = try await decode(data)
                    try await sessions.check(document.scope)
                    guard displayRevision == operation, self.index == index else { return nil }
                    if let imageBlocks {
                        do {
                            let digest = try await imageBlocks.digest(data)
                            let fingerprint = ImageBlockFingerprint(digest: digest, perceptualHash: await perceptualHash(result))
                            let match = try await imageBlocks.match(fingerprint, owner: document.scope.storage.accountID)
                            try await sessions.check(document.scope)
                            guard displayRevision == operation, self.index == index else { return nil }
                            contentFingerprint = fingerprint
                            blockedImage = match
                        } catch is CancellationError { return nil }
                        catch AppError.cancelled { return nil }
                        catch AppError.staleSession { return nil }
                        catch {
                            self.error = .unsupportedContent; imageFailureCode = "R_IMAGE_RULE_CHECK"
                            return nil
                        }
                    }
                    decodedIndex = index
                    return result
                } catch is CancellationError { return nil }
                catch AppError.cancelled { return nil }
                catch AppError.staleSession { return nil }
                catch {
                    guard !Task.isCancelled, displayRevision == operation, self.index == index else { return nil }
                    bytes = nil
                    let failure = error as? ReaderDecodeFailure ?? .pixels
                    try? await pipeline.discardCached(document: document, index: index)
                    guard !Task.isCancelled, displayRevision == operation else { return nil }
                    if attempt == 1 || failure == .dimensions {
                        self.error = .unsupportedContent; imageFailureCode = failure.rawValue; return nil
                    }
                }
            } else if error != .unsupportedContent { return nil }
            else if attempt == 1 {
                imageFailureCode = "R_RESPONSE_FORMAT_OR_LIMIT"; return nil
            }
            recoveringImage = true; error = nil
            try? await pipeline.discardCached(document: document, index: index)
        }
        return nil
    }
    /// Immutable evidence that this page was displayed, captured before an async task is queued.
    public struct DisplayedProgress: Sendable {
        fileprivate let owner: UUID
        fileprivate let revision: UUID
        fileprivate let value: ReadingProgress
        fileprivate let observedAt: ContinuousClock.Instant
    }
    private let progressOwner = UUID()
    public func captureDisplayedProgress(index: PageIndex, fraction: UnitFraction? = nil) -> DisplayedProgress? {
        guard self.index == index, bytes != nil || decodedIndex == index,
              let fraction = fraction ?? (try? UnitFraction(0)) else { return nil }
        return DisplayedProgress(owner: progressOwner, revision: revision,
            value: ReadingProgress(scope: document.scope.storage, galleryID: document.reference.key.galleryID,
                index: index, fraction: fraction, readingMode: progressModeOverride ?? mode, updatedAt: Date()), observedAt: .now)
    }
    /// A captured display intent may finish after the view is stopped. It still
    /// belongs to its original reader/scope; the database rejects older intents.
    public func displayed(_ progress: DisplayedProgress) async {
        guard progress.owner == progressOwner else { return }
        let ticket = progress.revision
        do {
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            try await database.saveAccountProgress(progress.value, observedAt: progress.observedAt)
            if revision == ticket { progressFailed = false }
        } catch is CancellationError { return }
        catch AppError.cancelled { return }
        catch {
            if !Task.isCancelled, revision == ticket {
                progressFailed = true
                let outcome = error as? AppError == .staleSession
                    ? AppOperationOutcome.cancelled : .failed(AppDiagnosticCode("R_PROGRESS_WRITE"))
                AppLog.shared.scheduleOperation(area: "reader", phase: "saveProgress", outcome: outcome, request: ticket)
            }
        }
    }
    /// Only a successfully decoded/displayed current page creates a new intent.
    public func displayed(index: PageIndex, fraction: UnitFraction? = nil) async {
        guard let progress = captureDisplayedProgress(index: index, fraction: fraction) else { return }
        await displayed(progress)
    }
    public func blockCurrentImage(note: String? = nil, expectedDigest: String? = nil, preview: Data? = nil) async throws -> BlockImageEntry {
        try await sessions.check(document.scope)
        guard let imageBlocks, decodedIndex == index, let digest = contentDigest else { throw AppError.invalidInput }
        guard expectedDigest == nil || expectedDigest == digest else { throw AppError.invalidInput }
        return try await saveImageBlock(service: imageBlocks, digest: digest,
                                        hash: contentFingerprint?.perceptualHash, note: note, preview: preview)
    }

    /// A visible thumbnail can supply the rule without opening the page or recording progress.
    public func blockPageImage(_ page: ReaderPage, summary: GallerySummary?, note: String? = nil,
        prepareThumbnail: @Sendable () async throws -> (hash: ImagePerceptualHash, preview: Data)? = { nil },
        prepareImage: @Sendable (Data) async throws -> (hash: ImagePerceptualHash?, preview: Data?)) async throws -> BlockImageEntry {
        guard let imageBlocks else { throw AppError.invalidInput }
        try await sessions.check(document.scope)
        guard page.reference.onSite(document.reference.key.site) == document.reference else { throw AppError.scopeMismatch }
        let thumbnail = try? await prepareThumbnail()
        try await sessions.check(document.scope)
        try Task.checkCancellation()
        if let thumbnail {
            let digest = try await imageBlocks.digest(thumbnail.preview)
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            return try await saveImageBlock(service: imageBlocks, digest: digest, hash: thumbnail.hash,
                                            note: note, preview: thumbnail.preview)
        }

        // EX details may use EH thumbnails. Resolve their page through the active
        // reader document without importing a page URL or count from the other site.
        if page.reference == document.reference { await document.seed(page, summary: summary) }
        let data = try await pipeline.load(document: document, index: page.index)
        let digest = try await imageBlocks.digest(data)
        let prepared = try await prepareImage(data)
        try await sessions.check(document.scope)
        try Task.checkCancellation()
        return try await saveImageBlock(service: imageBlocks, digest: digest, hash: prepared.hash,
                                        note: note, preview: prepared.preview)
    }

    private func saveImageBlock(service imageBlocks: ImageBlockService, digest: String, hash: ImagePerceptualHash?,
                                note: String?, preview: Data?) async throws -> BlockImageEntry {
        let owner = document.scope.storage.accountID
        let entry = try await imageBlocks.add(digest: digest, owner: owner, perceptualHash: hash, note: note)
        if let preview {
            try await sessions.check(document.scope)
            _ = try? await imageBlocks.savePreview(preview, for: entry, owner: owner)
        }
        try await sessions.check(document.scope)
        return entry
    }

    /// Older rules contain only a digest. Seeing the same decoded bytes again
    /// is the only time the reader can safely supply a missing preview.
    public func restoreBlockedImagePreview(makePreview: @MainActor () async throws -> Data) async -> Bool {
        guard let imageBlocks, let entry = blockedImage, contentDigest == entry.digest,
              decodedIndex == index else { return false }
        let ticket = revision
        do {
            try await sessions.check(document.scope)
            let owner = document.scope.storage.accountID
            guard try await imageBlocks.hasPreview(entry, owner: owner) == false else { return false }
            try Task.checkCancellation()
            guard revision == ticket else { return false }
            let data = try await makePreview()
            try await sessions.check(document.scope)
            try Task.checkCancellation()
            guard revision == ticket, blockedImage?.id == entry.id else { return false }
            return try await imageBlocks.savePreview(data, for: entry, owner: owner)
        } catch {
            // A preview is optional. Failure must not change the page mask or
            // change an already confirmed rule into a reader error.
            return false
        }
    }
    public func activeImageBlockMatcher() async throws -> ImageBlockMatcher {
        try await sessions.check(document.scope)
        guard let imageBlocks else { return ImageBlockMatcher([]) }
        let matcher = try await imageBlocks.matcher(owner: document.scope.storage.accountID)
        try await sessions.check(document.scope)
        try Task.checkCancellation()
        return matcher
    }

    public func removeCurrentImageBlock() async throws {
        try await sessions.check(document.scope)
        guard let imageBlocks, let entry = blockedImage else { throw AppError.invalidInput }
        try await imageBlocks.remove(entry, owner: document.scope.storage.accountID)
        try await sessions.check(document.scope)
    }
    public func decodeFailed(index: PageIndex) {
        guard self.index == index else { return }
        bytes = nil; error = .unsupportedContent
    }
    public func permitsLocalThumbnail(_ data: Data, perceptualHash: ImagePerceptualHash? = nil) async throws -> Bool {
        try await sessions.check(document.scope)
        guard let imageBlocks else { return true }
        let digest = try await imageBlocks.digest(data)
        let match = try await imageBlocks.match(.init(digest: digest, perceptualHash: perceptualHash),
                                                owner: document.scope.storage.accountID)
        try await sessions.check(document.scope)
        return match == nil
    }
    public func releaseCompressedBytes() { bytes = nil }
    public func prefetch(index: PageIndex) async -> Bool {
        await pipeline.prefetch(document: document, index: index)
    }
    public func stop() { revision = UUID(); displayRevision = UUID(); bytes = nil; decodedIndex = nil; loading = false; recoveringImage = false }
}
