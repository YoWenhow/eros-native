import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ErosCore

actor RequestGate {
    private var available: Int
    private var queue: [(UUID, CheckedContinuation<Void, any Error>)] = []
    init(limit: Int) { available = limit }
    var waitingCount: Int { queue.count }
    func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if available > 0 { available -= 1;return }
            try await withCheckedThrowingContinuation { queue.append((id,$0)) }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) {
        if let index = queue.firstIndex(where: { $0.0 == id }) { queue.remove(at: index).1.resume(throwing: CancellationError()) }
    }
    func release() {
        if queue.isEmpty { available += 1 } else { queue.removeFirst().1.resume() }
    }
}

/// The foreground transport keeps one connection pool. Its serial URLSession delegate routes
/// each task to the same size-limited receiver used by reader images and archive preparation.
final class ForegroundResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var receivers: [Int: BoundedResponseReceiver] = [:]

    func register(_ receiver: BoundedResponseReceiver, for task: URLSessionTask) {
        lock.withLock { receivers[task.taskIdentifier] = receiver }
    }
    func unregister(_ task: URLSessionTask) {
        lock.withLock { receivers[task.taskIdentifier] = nil }
    }
    private func receiver(for task: URLSessionTask) -> BoundedResponseReceiver? {
        lock.withLock { receivers[task.taskIdentifier] }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let receiver = receiver(for: dataTask) else { completionHandler(.cancel); return }
        receiver.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        receiver(for: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        receiver(for: task)?.urlSession(session, task: task, didCompleteWithError: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class URLSessionTransport: HTTPTransport, Sendable {
    private let session: URLSession
    private let delegate = ForegroundResponseDelegate()
    private let policy: NetworkPolicy
    private let credentials: (any RequestCredentials)?
    private let htmlGate = RequestGate(limit: 2)
    private let imageGate = RequestGate(limit: 3)
    public convenience init(policy: NetworkPolicy = NetworkPolicy(), credentials: (any RequestCredentials)? = nil,
                            requestTimeout: TimeInterval = 15, resourceTimeout: TimeInterval = 30) {
        self.init(policy: policy, configuration: .ephemeral, credentials: credentials,
            requestTimeout: requestTimeout, resourceTimeout: resourceTimeout)
    }
    init(policy: NetworkPolicy, configuration: URLSessionConfiguration, credentials: (any RequestCredentials)? = nil,
         requestTimeout: TimeInterval = 15, resourceTimeout: TimeInterval = 30) {
        self.policy = policy; self.credentials = credentials
        let config = configuration
        config.httpCookieStorage = nil;config.httpShouldSetCookies = false;config.urlCredentialStorage = nil;config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpMaximumConnectionsPerHost = 3
        session = URLSession(configuration: config,delegate: delegate,delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    public func send(request: HTTPRequest) async throws -> HTTPResponse {
        try policy.validate(request)
        try await credentials?.authorize(request)
        let isImage = request.headers.first { $0.key.lowercased() == "accept" }?.value.hasPrefix("image/") == true
        let gate = isImage ? imageGate : htmlGate
        let method: AppLogValue = .label(request.method == .post ? "POST" : "GET")
        try await gate.acquire()
        do {
            try Task.checkCancellation()
            let slot = CancellationSlot()
            let registration = UUID()
            try await credentials?.register(id: registration, scope: request.scope, cancel: { slot.cancel() })
            let work = Task { try await self.perform(request) }
            slot.install(work)
            let result: HTTPResponse
            do {
                result = try await withTaskCancellationHandler { try await work.value } onCancel: { slot.cancel() }
                await credentials?.unregister(id: registration)
            } catch {
                await credentials?.unregister(id: registration)
                throw error
            }
            await gate.release()
            let level: AppLogLevel? = isImage && result.status < 400 ? .debug : nil
            await AppLog.shared.record(.httpResponse, level: level, request: request.id, fields: [
                .method: method, .status: .integer(result.status)
            ])
            return result
        } catch {
            await gate.release()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            let failure = (error as? AppError) ?? .transport(code: (error as? URLError)?.errorCode ?? -1)
            await AppLog.shared.record(.httpFailure, request: request.id, fields: [
                .method: method, .transportCode: .integer(ReaderLog.failureCode(failure)),
                .failureKind: .label(ReaderLog.failureKind(failure))
            ])
            throw failure
        }
    }
    private func perform(_ request: HTTPRequest) async throws -> HTTPResponse {
        var url = request.url
        var maximumBytes = policy.maximumForegroundBytes(for: request, at: url)
        for hop in 0...3 {
            try Task.checkCancellation()
            var wire = URLRequest(url: url);wire.httpMethod = request.method.rawValue;wire.httpBody = request.body;wire.allHTTPHeaderFields = request.headers
            wire.httpShouldHandleCookies = false
            let sessionCookie = try await credentials?.cookieHeader(url: url, scope: request.scope)
            wire.setValue(galleryCookieHeader(sessionCookie, request: request, url: url), forHTTPHeaderField: "Cookie")
            try Task.checkCancellation()
            let receiver = BoundedResponseReceiver(request: request, maximumBytes: maximumBytes,
                session: session, wire: wire, delegate: delegate)
            let response = try await withTaskCancellationHandler { try await receiver.run() } onCancel: { receiver.cancel() }
            try Task.checkCancellation()
            let finalURL = response.finalURL
            try await credentials?.receive(headers: response.headers, url: finalURL, scope: request.scope)
            guard [301,302,303,307,308].contains(response.status), request.method == .get,
                  let location = ResponseClassifier.header("location",in: response), let next = URL(string: location,relativeTo: finalURL)?.absoluteURL else { return response }
            if policy.isLogin(next) { return response }
            if ImageSearchEndpoint.isImageResultRead(request),
               !ImageSearchEndpoint.isCanonicalResultRedirect(from: url, to: next, scope: request.scope, policy: policy) {
                return response
            }
            // Even another trusted CDN/site cannot inherit this request's headers.
            guard next.host?.lowercased() == request.url.host?.lowercased(), hop < 3 else { throw AppError.accessDenied }
            try policy.validate(next,scope: request.scope,allowMedia: request.headers["Accept"]?.hasPrefix("image/") == true)
            maximumBytes = min(maximumBytes, policy.maximumForegroundBytes(for: request, at: next))
            url = next
        }
        throw AppError.accessDenied
    }

    private func galleryCookieHeader(_ sessionCookie: String?, request: HTTPRequest, url: URL) -> String? {
        guard policy.isGalleryHTMLRead(request, at: url) else { return sessionCookie }
        // The website accepts this request cookie for its content-warning interstitial.
        var flags = ["nw"]
        if request.headers["Accept"] == "text/html" { flags.append("datatags") }
        let cookies = (sessionCookie ?? "").split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { cookie in
                let name = cookie.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
                return name.map { !flags.contains($0) } ?? true
            }
        return (cookies + flags.map { $0 + "=1" }).joined(separator: "; ")
    }
}

final class CancellationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: Task<HTTPResponse, any Error>?
    func install(_ task: Task<HTTPResponse, any Error>) {
        lock.lock(); self.task = task; let cancel = cancelled; lock.unlock()
        if cancel { task.cancel() }
    }
    func cancel() {
        lock.lock(); cancelled = true; let task = task; lock.unlock()
        task?.cancel()
    }
}
