import Foundation
import UIKit
import ErosCore
import ErosNetworking
import ErosServices
import ErosSession

/// Background delegate persists an inbox before acknowledging OS events. The
/// receipt receiver promotes files through the shared SQLite generation.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloads()
    static let identifier = "org.erosnative.app.downloads.v1"
    let displayDownloads = DisplayDownloadActivity()
    private let lock = NSLock()
    private let inbox = BackgroundDownloadInbox(directory: StorageLayout.production.inbox)
    private var records: [String: BackgroundDownloadInbox.Record] = [:]
    private var restoredDisplayLeases: [String: UUID] = [:]
    private var receiptRoute: BackgroundReceiptRoute?

    func installReceiptRoute(_ route: BackgroundReceiptRoute) {
        lock.lock()
        guard route.lease.isActive else { lock.unlock(); return }
        receiptRoute = route
        let ready = records.values.filter { $0.complete && !handoff.hasWaiter(for: $0.ticket) }.map(\.ticket)
        lock.unlock()
        // Replay one bounded image at a time away from the caller's MainActor.
        Task {
            for ticket in ready {
                guard route.lease.isActive else { return }
                guard let bytes = try? self.completed(ticket: ticket, lease: route.lease) else { continue }
                try? await route.deliver(ticket, bytes: bytes)
            }
        }
    }

    func parkForMaintenance() {
        lock.lock()
        receiptRoute = nil
        admissions = BackgroundTransferAdmissions()
        let parked = handoff.takeAll()
        lock.unlock()
        // The waiter is retired, while the daemon task and its record remain.
        for waiter in parked { waiter(.failure(CancellationError())) }
    }

    private func checkDelivery(_ lease: StorageLease) throws {
        guard receiptRoute?.lease === lease else { throw AppError.cancelled }
        try lease.check()
    }

    private var handoff = BackgroundTransferHandoff()
    private var events = BackgroundSessionEvents()
    private var session: URLSession?
    private var storageFailed = false
    private var admissions = BackgroundTransferAdmissions()
    private let policy = ImagePipeline.productionPolicy
    private var probeArmed = false
    private var probeTask: URLSessionDownloadTask?
    private var probeKey: String?
    private var probeBackground = false
    private var probeMessage = "未运行"
    var probeStatus: String { lock.lock(); defer { lock.unlock() }; return probeMessage }
    func armProbe() {
        lock.lock(); defer { lock.unlock() }
        guard probeKey == nil else { return }
        probeArmed = true; probeBackground = false
        probeMessage = "已启用：请开始或继续未完成下载，等待收到字节后暂停的提示。"
    }
    func endProbe() {
        lock.lock(); let task = probeTask
        probeArmed = false; probeTask = nil; probeKey = nil; probeBackground = false
        probeMessage = "已退出定向测试，正常下载继续"
        lock.unlock(); task?.resume()
    }
    func resumeProbeInBackground() {
        lock.lock()
        guard let task = probeTask, probeKey != nil else { lock.unlock(); return }
        probeTask = nil; probeBackground = true
        probeMessage = "已进入后台并恢复同一系统任务，等待真实收件"
        let record = task.taskDescription.flatMap { records[$0] }
        lock.unlock()
        if let record { Task { await ReaderLog.record(.backgroundProbeResumed, request: record.ticket.jobID, attempt: 2, pageIndex: record.ticket.index.value, phase: "sameSystemTask") } }
        task.resume()
    }
    private func timeoutProbe(key: String, suspendedTask: URLSessionDownloadTask) {
        lock.lock()
        guard probeKey == key, probeTask === suspendedTask else { lock.unlock(); return }
        probeTask = nil; probeKey = nil; probeBackground = false
        probeMessage = "未完成：等待锁屏超时，已恢复正常下载，可重新启用"
        lock.unlock(); suspendedTask.resume()
    }
    private override init() { super.init() }

    private func reconnect(protectedStorageAvailable: Bool = true) throws -> URLSession {
        lock.lock(); defer { lock.unlock() }
        if let session { return session }

        // Reconnecting can deliver temporary files immediately. Restore their
        // identities before the system has a delegate to call.
        records = try inbox.load(protectedStorageAvailable: protectedStorageAvailable)
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
        config.waitsForConnectivity = true
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
        // Background sessions retry request timeouts themselves. Bound the complete
        // single-image transfer so the coordinator can choose a recovery attempt or report failure.
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 90
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let connected = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = connected
        return connected
    }
    private func save() throws { try inbox.save(records) }
    func attachCompletion(_ completion: @escaping @Sendable () -> Void, protectedStorageAvailable: Bool) {
        lock.lock()
        let finished = events.register(completion)
        lock.unlock()
        if let finished { DispatchQueue.main.async(execute: finished); return }
        resumePendingEvents(protectedStorageAvailable: protectedStorageAvailable)
    }

    var hasPendingEvents: Bool {
        lock.lock(); defer { lock.unlock() }
        return events.isPending
    }

    func resumePendingEvents(protectedStorageAvailable: Bool) {
        lock.lock()
        let needsConnection = events.isPending && session == nil
        lock.unlock()
        guard needsConnection else { return }
        do {
            _ = try reconnect(protectedStorageAvailable: protectedStorageAvailable)
            Task { await AppLog.shared.record(.backgroundSessionConnected) }
        } catch StorageMaintenanceError.protectedDataUnavailable {
            Task { await AppLog.shared.record(.backgroundSessionDeferred) }
        } catch {
            Task { await AppLog.shared.record(.backgroundSessionFailed) }
        }
    }

    func reconcile(generation: BackgroundDownloadRecovery.Generation) async throws {
        let lease = generation.storage.lease
        try lease.check()
        let session = try reconnect()
        let snapshot = try recoveryRecords(lease: lease)
        let tasks = await session.allTasks
        let eligible = try await generation.eligibleTickets(snapshot.values.map(\.ticket))
        try reconcile(tasks: tasks, snapshot: snapshot, eligible: eligible, lease: lease)
    }

    private func recoveryRecords(lease: StorageLease) throws -> [String: BackgroundDownloadInbox.Record] {
        try lock.withLock {
            try lease.check()
            if storageFailed {
                records = try inbox.load()
                storageFailed = false
            }
            return records
        }
    }

    private func reconcile(tasks: [URLSessionTask], snapshot: [String: BackgroundDownloadInbox.Record],
                           eligible: [BackgroundTransferTicket: DownloadJob], lease: StorageLease) throws {
        try lease.admit()
        defer { lease.finish() }
        let taskIDs = Set(tasks.map(\.taskIdentifier))
        let liveTaskIDs = Set(tasks.filter { $0.state == .running || $0.state == .suspended }.map(\.taskIdentifier))
        let (retainedTaskIDs, completions) = try lock.withLock {
            try lease.check()
            var recovered = records
            var examined: [String] = []
            var retired: [BackgroundDownloadInbox.Record] = []
            var received: [(BackgroundDownloadInbox.Record, Data)] = []
            var displayJobs: [(BackgroundTransferTicket, GalleryID)] = []
            for (key, record) in records {
                // The async eligibility result only owns the tasks it examined.
                guard let previous = snapshot[key], previous.ticket == record.ticket,
                      previous.taskID == record.taskID else { continue }
                examined.append(key)
                guard let job = eligible[record.ticket] else {
                    recovered.removeValue(forKey: key)
                    retired.append(record)
                    continue
                }
                guard !record.complete else { continue }
                if let bytes = try? inbox.read(record.ticket), (try? DownloadImageValidation.validate(bytes)) != nil {
                    recovered[key]?.complete = true
                    recovered[key]?.errorCode = nil
                    if handoff.hasWaiter(for: record.ticket) { received.append((record, bytes)) }
                } else if !taskIDs.contains(record.taskID) {
                    recovered[key]?.errorCode = NSURLErrorCancelled
                } else if record.errorCode == nil, liveTaskIDs.contains(record.taskID), job.variant == .display {
                    displayJobs.append((record.ticket, job.reference.key.galleryID))
                }
            }
            // Publish the reconciled manifest before discarding any obsolete bytes.
            do { try inbox.save(recovered) }
            catch { storageFailed = true; throw error }
            records = recovered
            var completions: [BackgroundTransferHandoff.Delivery] = []
            for key in examined { releaseRestoredDisplayLease(key) }
            for key in restoredDisplayLeases.keys where records[key] == nil { releaseRestoredDisplayLease(key) }
            for record in retired {
                let ticket = record.ticket
                admissions.retire(ticket)
                try? inbox.remove(ticket)
                if let waiter = handoff.take(ticket, taskID: record.taskID) {
                    completions.append { waiter(.failure(AppError.staleSession)) }
                }
            }
            for (record, bytes) in received {
                if let waiter = handoff.take(record.ticket, taskID: record.taskID) {
                    completions.append { waiter(.success(bytes)) }
                }
            }
            for (ticket, galleryID) in displayJobs {
                let (lease, revoke) = displayDownloads.reserve(ticket, galleryID: galleryID)
                restoredDisplayLeases[ticket.key] = lease
                completions.append(revoke)
            }
            return (Set(records.values.map(\.taskID)), completions)
        }
        for task in tasks {
            if !retainedTaskIDs.contains(task.taskIdentifier) { task.cancel() }
            else if task.state == .suspended { task.resume() }
        }
        for complete in completions { complete() }
    }
    func load(ticket: BackgroundTransferTicket, document: ReaderDocument, index: PageIndex, resolver: LiveImagePageResolver, sessions: any SessionProvider, gate: DownloadDispatchGate, lease: StorageLease, receipts: BackgroundReceiptReceiver, reason: ImageResolutionReason) async throws -> Data {
        let attempt = try lock.withLock {
            try checkDelivery(lease)
            return try admissions.begin(ticket)
        }
        defer { lock.withLock { _ = admissions.end(attempt) } }
        return try await receipts.loadUnlessCommitted(ticket: ticket) {
            try await self.loadAdmitted(attempt, document: document, index: index, resolver: resolver,
                sessions: sessions, gate: gate, lease: lease, reason: reason)
        }
    }

    private func loadAdmitted(_ attempt: BackgroundTransferAdmissions.Attempt, document: ReaderDocument,
        index: PageIndex, resolver: LiveImagePageResolver, sessions: any SessionProvider, gate: DownloadDispatchGate,
        lease: StorageLease, reason: ImageResolutionReason) async throws -> Data {
        let ticket = attempt.ticket
        let refresh = reason != .initial
        var phase: StaticString = "inbox"
        do {
            if !refresh, let bytes = try completed(ticket: ticket, lease: lease) {
                await ReaderLog.record(.backgroundInboxHit, request: ticket.jobID, pageIndex: index.value)
                return bytes
            }
            let scope=document.scope
            try await requireDispatch(scope: scope, ticket: ticket, sessions: sessions, gate: gate)
            if refresh { try discardFailedTransfer(attempt, lease: lease) }
            phase = "catalogue"
            let resolutionPhase: StaticString
            switch reason {
            case .initial: resolutionPhase = "initial"
            case .retryDownloadAddress: resolutionPhase = "sameAddress"
            case .retryDownloadSource: resolutionPhase = "candidateSource"
            default: resolutionPhase = "freshHTML"
            }
            await ReaderLog.record(.backgroundResolving, request: ticket.jobID, pageIndex: index.value, phase: resolutionPhase)
            let page = try await document.page(at: index)
            phase = "imagePage"
            try await requireDispatch(scope: scope, ticket: ticket, sessions: sessions, gate: gate)
            let reference = document.reference
            let resolution = try await resolver.resolveBackgroundImage(request: ImageResolutionRequest(page: page, scope: scope, reason: reason))
            let image = resolution.image
            guard image.scope == scope, image.page.reference == reference, image.page.index == index else { throw AppError.parseMismatch }
            try await requireDispatch(scope: scope, ticket: ticket, sessions: sessions, gate: gate)
            try Task.checkCancellation()
            phase = "mediaAddress"
            await ReaderLog.record(.backgroundResolved, request: ticket.jobID, url: image.url, pageIndex: index.value)
            let admission: BackgroundImageAdmission
            do {
                admission = try BackgroundImageAdmission(resolution: resolution, ticket: ticket, policy: policy)
            } catch AppError.accessDenied {
                throw ReaderAccessFailure(.mediaAddress)
            }
            phase = "submitOrTransfer"
            return try await transfer(admission, attempt: attempt, scope: scope, gate: gate, lease: lease)
        } catch {
            let cause: any Error
            if let transfer = error as? PageDownloadTransferFailure { cause = transfer.cause }
            else { cause = error }
            await ReaderLog.record(.backgroundPhaseFailed, request: ticket.jobID, transportCode: ReaderLog.failureCode(cause),
                pageIndex: index.value, phase: phase, failureKind: ReaderLog.failureKind(cause))
            throw error
        }
    }
    private func requireDispatch(scope: SessionScope, ticket: BackgroundTransferTicket,
                                 sessions: any SessionProvider, gate: DownloadDispatchGate) async throws {
        let current = try await sessions.current()
        guard current.scope == scope, current.permitsNetwork, await gate.permits(scope, ticket: ticket) else {
            throw AppError.staleSession
        }
        try Task.checkCancellation()
    }

    // Called under the background inbox lock. A restored daemon task and its
    // later coordinator worker hold separate leases.
    private func releaseRestoredDisplayLease(_ key: String) {
        if let lease = restoredDisplayLeases.removeValue(forKey: key) { displayDownloads.release(lease) }
    }

    // Retry changes URL/task identity but never revives a cancelled ticket.
    private func discardFailedTransfer(_ attempt: BackgroundTransferAdmissions.Attempt, lease: StorageLease) throws {
        let ticket = attempt.ticket
        lock.lock()
        do {
            try checkDelivery(lease)
            guard admissions.contains(attempt) else { throw CancellationError() }
            guard records[ticket.key].map({ $0.ticket == ticket }) ?? true else { throw AppError.staleSession }
        }
        catch { lock.unlock(); throw error }
        releaseRestoredDisplayLease(ticket.key)
        let taskID = records.removeValue(forKey: ticket.key)?.taskID
        try? inbox.remove(ticket)
        do { try save() } catch { storageFailed = true }
        let session = self.session
        lock.unlock()
        if let taskID { session?.getAllTasks { tasks in tasks.filter { $0.taskIdentifier == taskID }.forEach { $0.cancel() } } }
    }
    private func transfer(_ admission: BackgroundImageAdmission, attempt: BackgroundTransferAdmissions.Attempt, scope: SessionScope, gate: DownloadDispatchGate, lease: StorageLease) async throws -> Data {
        let ticket = admission.ticket
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    do {
                        try await gate.submit(scope: scope, ticket: ticket) {
                            self.start(admission, attempt: attempt, lease: lease, continuation: continuation)
                        }
                    }
                    catch {continuation.resume(throwing:error)}
                }
            }
        } onCancel: { self.finishTransfer(ticket, cancelling: attempt, lease: lease) }
    }
    private func completed(ticket: BackgroundTransferTicket, lease: StorageLease) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        try checkDelivery(lease)
        guard let record = records[ticket.key], record.ticket == ticket, record.complete else { return nil }
        return try inbox.read(ticket)
    }
    private func start(_ admission: BackgroundImageAdmission, attempt: BackgroundTransferAdmissions.Attempt, lease: StorageLease, continuation: CheckedContinuation<Data, any Error>) {
        let ticket = admission.ticket
        BackgroundTransferHandoff.perform(after: lock) {
            do {
                try checkDelivery(lease)
                guard attempt.ticket == ticket, admissions.contains(attempt) else { throw CancellationError() }
                guard !storageFailed else { throw AppError.storageFull }
                guard let session, !handoff.hasWaiter(for: ticket) else { throw AppError.invalidInput }
                let old = records[ticket.key]
                guard old.map({ $0.ticket == ticket }) ?? true else { throw AppError.staleSession }
                if old?.complete == true {
                    let bytes = try inbox.read(ticket)
                    return { continuation.resume(returning: bytes) }
                }
                let waiter: BackgroundTransferHandoff.Waiter = { continuation.resume(with: $0) }
                if let old, old.errorCode == nil || (old.errorCode == NSURLErrorCancelled && events.isPending) {
                    // A restored completion can arrive after allTasks stops listing it.
                    handoff.register(waiter, for: ticket, taskID: old.taskID)
                    return nil
                }
                var request = URLRequest(url: admission.url, timeoutInterval: 20)
                request.httpShouldHandleCookies = false
                request.setValue("image/*", forHTTPHeaderField: "Accept")
                events.submittedTransfer()
                let task = session.downloadTask(with: request)
                task.taskDescription = ticket.key
                records[ticket.key] = BackgroundDownloadInbox.Record(ticket: ticket, site: ticket.storage.site,
                    taskID: task.taskIdentifier, complete: false, errorCode: nil, reloadImageSHA256: admission.reloadImageSHA256)
                do { try save() }
                catch {
                    records.removeValue(forKey: ticket.key)
                    return { task.cancel(); continuation.resume(throwing: error) }
                }
                handoff.register(waiter, for: ticket, taskID: task.taskIdentifier)
                let phase: StaticString? = admission.reloadImageSHA256 == nil ? nil : "originImage"
                TransferProgress.shared.begin(id: "download:" + ticket.key, owner: .download(ticket.storage, ticket.jobID))
                return {
                    Task { await ReaderLog.record(.backgroundSubmitted, request: ticket.jobID, pageIndex: ticket.index.value, phase: phase) }
                    task.resume()
                }
            } catch {
                return { continuation.resume(throwing: error) }
            }
        }
    }
    private func finishTransfer(_ ticket: BackgroundTransferTicket, cancelling attempt: BackgroundTransferAdmissions.Attempt?, lease: StorageLease) {
        lock.lock()
        guard (try? checkDelivery(lease)) != nil,
              records[ticket.key].map({ $0.ticket == ticket }) ?? true else { lock.unlock(); return }
        if let attempt {
            guard attempt.ticket == ticket, admissions.end(attempt) else { lock.unlock(); return }
        } else {
            // Durable acknowledgement also retires a competing, still-resolving load.
            admissions.retire(ticket)
        }
        TransferProgress.shared.finish(id:"download:"+ticket.key)
        if probeKey == ticket.key { probeTask = nil; probeKey = nil; probeBackground = false; probeMessage = "未完成：任务已取消或切换，请重新启用" }
        releaseRestoredDisplayLease(ticket.key)
        let taskID = records.removeValue(forKey: ticket.key)?.taskID
        let waiter = taskID.flatMap { handoff.take(ticket, taskID: $0) }
        try? inbox.remove(ticket); do { try save() } catch { storageFailed = true }
        let session = self.session
        lock.unlock()
        waiter?(.failure(CancellationError()))
        if let taskID { session?.getAllTasks { tasks in tasks.filter { $0.taskIdentifier == taskID }.forEach { $0.cancel() } } }
    }
    func acknowledge(_ ticket: BackgroundTransferTicket, lease: StorageLease) {
        finishTransfer(ticket, cancelling: nil, lease: lease)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > ImagePipeline.maximumBytes || totalBytesExpectedToWrite > ImagePipeline.maximumBytes {
            downloadTask.cancel()
            return
        }
        guard let key = downloadTask.taskDescription else { return }
        let taskID = downloadTask.taskIdentifier
        let held = lock.withLock { () -> BackgroundTransferTicket? in
            guard self.session === session, let record = records[key], record.taskID == taskID,
                  !record.complete else { return nil }
            let progressID = "download:" + key
            TransferProgress.shared.begin(id: progressID, owner: .download(record.ticket.storage, record.ticket.jobID), replacing: false)
            TransferProgress.shared.update(id: progressID, received: totalBytesWritten, expected: totalBytesExpectedToWrite, delta: bytesWritten)
            guard probeArmed, totalBytesWritten > 0, DownloadApplicationState.shared.value == 0 else { return nil }
            probeArmed = false
            probeKey = key
            probeBackground = false
            return record.ticket
        }
        guard let held else { return }
        downloadTask.suspend()
        let retained = lock.withLock {
            guard probeKey == key, let record = records[key], record.taskID == taskID,
                  record.ticket == held, !record.complete else { return false }
            probeTask = downloadTask
            probeMessage = "已收到真实字节并暂停传输：请现在锁屏，等待60秒后返回。"
            return true
        }
        guard retained else { downloadTask.resume(); return }
        Task { await ReaderLog.record(.backgroundProbeHeld, request: held.jobID, attempt: 0, pageIndex: held.index.value, phase: "receivedBytesThenSuspend") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) { [weak self, weak downloadTask] in
            guard let downloadTask else { return }
            self?.timeoutProbe(key: key, suspendedTask: downloadTask)
        }
        if DownloadApplicationState.shared.value == 2 { resumeProbeInBackground() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription else { return }
        let taskID = downloadTask.taskIdentifier
        guard let record = lock.withLock({ () -> BackgroundDownloadInbox.Record? in
            guard self.session === session, let record = records[key], record.taskID == taskID,
                  !record.complete else { return nil }
            return record
        }) else { return }
        let response = downloadTask.response as? HTTPURLResponse
        var phase: StaticString = "response"
        // Read the URLSession temporary file synchronously, while the callback owns it.
        let received = Result { try readDownload(at: location, response: response, record: record, phase: &phase) }
        BackgroundTransferHandoff.perform(after: lock) {
            guard let current = records[key], current.ticket == record.ticket, current.taskID == taskID,
                  !current.complete else { return nil }
            defer { releaseRestoredDisplayLease(key) }
            TransferProgress.shared.finish(id: "download:" + key)
            do {
                let bytes = try received.get()
                phase = "inboxWrite"
                let deliver = try handoff.receive(bytes, ticket: record.ticket, taskID: taskID,
                    inbox: inbox, records: &records, route: receiptRoute)
                let state = DownloadApplicationState.shared.value
                var probePassed: Bool?
                if probeKey == key {
                    let passed = probeBackground && state == 2
                    probePassed = passed
                    probeMessage = passed ? "PASS：同一任务进入后台后收件并持久保存" : "未覆盖：传输在进入后台前已完成，请重新启用后换未下载页"
                    probeTask = nil
                    probeKey = nil
                    probeBackground = false
                }
                return {
                    Task { [probePassed] in
                        if let probePassed {
                            await ReaderLog.record(.backgroundProbeResult, request: record.ticket.jobID, attempt: state,
                                pageIndex: record.ticket.index.value, phase: probePassed ? "PASS" : "NOT_COVERED")
                        }
                        await ReaderLog.record(.backgroundReceived, request: record.ticket.jobID, attempt: state,
                            status: response?.statusCode, pageIndex: record.ticket.index.value, phase: "inboxDurable")
                    }
                    deliver?()
                }
            } catch {
                records[key]?.errorCode = (error as NSError).code
                try? save()
                let failedPhase = phase
                let failure: any Error
                if let cause = error as? AppError { failure = PageDownloadTransferFailure(cause) }
                else { failure = error }
                let waiter = handoff.take(record.ticket, taskID: taskID)
                return {
                    Task {
                        await ReaderLog.record(.backgroundPhaseFailed, request: record.ticket.jobID, status: response?.statusCode,
                            transportCode: ReaderLog.failureCode(error), pageIndex: record.ticket.index.value, phase: failedPhase,
                            failureKind: ReaderLog.failureKind(error))
                    }
                    waiter?(.failure(failure))
                }
            }
        }
    }

    private func readDownload(at location: URL, response: HTTPURLResponse?, record: BackgroundDownloadInbox.Record,
                              phase: inout StaticString) throws -> Data {
        guard let response, let url = response.url else { throw AppError.unsupportedContent }
        let status = response.statusCode
        // The OS follows redirects. Recheck the actual response destination
        // against the ticket's exact origin address or the existing media policy.
        phase = "finalAddress"
        try BackgroundImageAdmission.validateResponse(url, record: record, policy: policy)
        phase = "responseStatus"
        let statusError = BackgroundImageResponse.error(forStatus: status)
        if let statusError, statusError != .imageExpired { throw statusError }
        phase = "mimeAndSize"
        let mime = response.mimeType?.lowercased()
        if mime == nil || mime?.hasPrefix("text/") == true, let handle = try? FileHandle(forReadingFrom: location) {
            defer { try? handle.close() }
            if let prefix = try handle.read(upToCount: BackgroundImageResponse.textPrefixLimit),
               let error = BackgroundImageResponse.error(inTextPrefix: prefix) { throw error }
        }
        if let statusError { throw statusError }
        guard mime?.hasPrefix("image/") == true else { throw AppError.unsupportedContent }
        let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= ImagePipeline.maximumBytes,
              BackgroundImageResponse.containsCompleteFile(status: status,
                contentRange: response.value(forHTTPHeaderField: "Content-Range"), fileBytes: size)
        else { throw AppError.unsupportedContent }
        let bytes = try Data(contentsOf: location)
        phase = "decode"
        do { try DownloadImageValidation.validate(bytes) }
        catch { throw BackgroundImageResponse.error(inTextPrefix: bytes) ?? AppError.unsupportedContent }
        return bytes
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let key = task.taskDescription else { return }
        let taskID = task.taskIdentifier
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let receivedBytes = task.countOfBytesReceived > 0
        BackgroundTransferHandoff.perform(after: lock) {
            guard self.session === session, let record = records[key], record.taskID == taskID,
                  !record.complete else { return nil }
            defer { releaseRestoredDisplayLease(key) }
            // didFinishDownloadingTo already classified an HTTP or file error.
            // The subsequent success callback carries no better error information.
            guard error != nil || record.errorCode == nil else { return nil }
            if probeKey == key {
                probeTask = nil
                probeKey = nil
                probeBackground = false
                probeMessage = "未通过：定向任务失败，请导出诊断"
            }
            let failure = status.flatMap(BackgroundImageResponse.error(forStatus:))
                ?? error.map { AppError.transport(code: ($0 as NSError).code) } ?? .unsupportedContent
            let code = ReaderLog.failureCode(failure)
            TransferProgress.shared.finish(id: "download:" + key)
            records[key]?.errorCode = code
            do { try save() } catch { storageFailed = true }
            let waiter = handoff.take(record.ticket, taskID: taskID)
            return {
                Task {
                    await ReaderLog.record(.backgroundTransferFailed, request: record.ticket.jobID, status: status,
                        transportCode: code, pageIndex: record.ticket.index.value, phase: "taskCompletion",
                        failureKind: ReaderLog.failureKind(failure))
                }
                waiter?(.failure(PageDownloadTransferFailure(failure, receivedBytes: receivedBytes)))
            }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust { completionHandler(.performDefaultHandling, nil) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        guard self.session === session else { lock.unlock(); return }
        let pending = events.finish()
        let missing = records.values.filter { !$0.complete && $0.errorCode == NSURLErrorCancelled }
            .compactMap { handoff.take($0.ticket, taskID: $0.taskID) }
        lock.unlock()
        for waiter in missing { waiter(.failure(AppError.transport(code: NSURLErrorCancelled))) }
        Task {
            await ReaderLog.record(.backgroundFinishedEvents, request: UUID())
            await MainActor.run { pending.forEach { $0() } }
        }
    }
}

@MainActor final class NativeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DownloadApplicationState.shared.start()
        Task {
            try? await AppLog.shared.maintain()
            await AppLog.shared.record(.applicationLaunched)
        }
        return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundDownloads.identifier else { completionHandler(); return }
        let available = NativeProtectedStorage.isAvailable
        if available {
            let state = application.applicationState.rawValue
            Task { await ReaderLog.record(.backgroundWakeup, request: UUID(), attempt: state) }
        }
        let completion = BackgroundCompletion(completionHandler)
        BackgroundDownloads.shared.attachCompletion({ completion.call() }, protectedStorageAvailable: available)
        if available { NativeDownloadRecovery.wakeIfAvailable() }
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        Task { try? await AppLog.shared.maintain() }
        let background = BackgroundDownloads.shared
        let pending = background.hasPendingEvents
        background.resumePendingEvents(protectedStorageAvailable: NativeProtectedStorage.isAvailable)
        if pending { NativeDownloadRecovery.wakeIfAvailable() }
    }
}
private final class BackgroundCompletion: @unchecked Sendable {
    private let closure: () -> Void
    init(_ closure: @escaping () -> Void) { self.closure = closure }
    func call() { closure() }
}

/// Capture state at delegate receipt time, not when an async logging task later runs.
private final class DownloadApplicationState: @unchecked Sendable {
    static let shared = DownloadApplicationState()
    private let lock = NSLock()
    private var state = -1
    private var observers: [NSObjectProtocol] = []
    var value: Int { lock.lock(); defer { lock.unlock() }; return state }
    private func update(_ value: Int) {
        lock.lock(); state = value; lock.unlock()
        if value == 2 { BackgroundDownloads.shared.resumeProbeInBackground() }
        Task { @MainActor in
            guard NativeProtectedStorage.isAvailable else { return }
            switch value {
            case 0:
                try? await AppLog.shared.maintain()
                await AppLog.shared.record(.applicationForeground)
            case 2:
                await AppLog.shared.record(.applicationBackground)
            default:
                break
            }
            await ReaderLog.record(.backgroundLifecycle, request: UUID(), attempt: value, phase: "applicationNotification")
        }
    }
    @MainActor func start() {
        guard observers.isEmpty else { return }
        update(UIApplication.shared.applicationState.rawValue)
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.significantTimeChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { try? await AppLog.shared.maintain() }
        })
        for (notification, value) in [(UIApplication.didBecomeActiveNotification, 0), (UIApplication.willResignActiveNotification, 1), (UIApplication.didEnterBackgroundNotification, 2)] {
            observers.append(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in self?.update(value) })
        }
    }
}
