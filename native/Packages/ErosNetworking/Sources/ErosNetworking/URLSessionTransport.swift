import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ErosCore

/// Request-local hints only. The normal policy, gates, deadlines and cookie providers still apply.
public enum LibraryRequestPriority {
    @TaskLocal public static var initialPage = false
}

/// Only the account owner may invalidate a saved login. A proxy timeout,
/// challenge, unavailable gallery or media denial is not a login verdict.
public protocol SiteLoginObserver: Sendable {
    func loginRequired(at url: URL, scope: SessionScope, sentCookie: String) async throws
}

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

/// Stateless conversion shared by the two bounded data delegates.
enum HTTPResponseFields {
    static func failure(_ error: any Error) -> any Error {
        let urlError = error as? URLError
        if urlError?.code == .cancelled { return CancellationError() }
        return AppError.transport(code: urlError?.errorCode ?? -1)
    }

    static func headers(_ response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headers[String(describing: key)] = String(describing: value)
        }
        return headers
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
    // A pool owns only connections and the task-to-receiver map. Credentials, validation
    // and response cookies remain attached to the requesting transport.
    private final class Pool: Sendable {
        let delegate = ForegroundResponseDelegate()
        let session: URLSession
        init(_ configuration: URLSessionConfiguration) {
            session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        }
        deinit { session.invalidateAndCancel() }
    }
    private let pool: Pool
    private let startupLimits: (request: TimeInterval, resource: Duration)?
    private let policy: NetworkPolicy
    private let credentials: (any RequestCredentials)?
    private let htmlGate: RequestGate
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
        pool = Pool(config)
        htmlGate = RequestGate(limit: 2)
        startupLimits = nil
    }

    private init(reusing base: URLSessionTransport, staged: any RequestCredentials) {
        pool = base.pool
        htmlGate = base.htmlGate
        policy = NetworkPolicy(parsing: base.policy.parsing)
        credentials = staged
        startupLimits = (8, .seconds(10))
    }

    public func startupVerification(using staged: any RequestCredentials) -> URLSessionTransport {
        URLSessionTransport(reusing: self, staged: staged)
    }

    public func send(request: HTTPRequest) async throws -> HTTPResponse {
        try policy.validate(request)
        if startupLimits != nil {
            guard request.method == .get, request.url.path == SiteConfigurationEndpoint.path,
                  request.url.query == nil, request.url.fragment == nil,
                  request.url.host == policy.parsing.host(for: request.scope.storage.site) else { throw AppError.accessDenied }
        }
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
            if let startupLimits { wire.timeoutInterval = startupLimits.request }
            let interactive = startupLimits != nil || LibraryRequestPriority.initialPage
            #if canImport(Darwin)
            if interactive { wire.networkServiceType = .responsiveData }
            #endif
            wire.httpShouldHandleCookies = false
            let sessionCookie = try await credentials?.cookieHeader(url: url, scope: request.scope)
            wire.setValue(galleryCookieHeader(sessionCookie, request: request, url: url), forHTTPHeaderField: "Cookie")
            try Task.checkCancellation()
            let receiver = BoundedResponseReceiver(request: request, maximumBytes: maximumBytes,
                session: pool.session, wire: wire, delegate: pool.delegate)
            let response = try await withTaskCancellationHandler { try await receiver.run(resourceLimit: startupLimits?.resource, interactive: interactive) } onCancel: { receiver.cancel() }
            try Task.checkCancellation()
            let finalURL = response.finalURL
            if let owner = credentials as? any SiteLoginObserver, let sessionCookie,
               finalURL.host == policy.parsing.host(for: request.scope.storage.site),
               !request.headers.contains(where: { $0.key.lowercased() == "accept" && $0.value.lowercased().hasPrefix("image/") }) {
                let loginRedirect = (300...399).contains(response.status) &&
                    ResponseClassifier.header("location", in: response).flatMap {
                        URL(string: $0, relativeTo: finalURL)?.absoluteURL
                    }.map { policy.isLogin($0) } == true
                if response.status == 401 || loginRedirect || policy.isLogin(finalURL) ||
                    (request.method == .get && policy.parsing.hasLoginChallenge(response, isLogin: policy.isLogin)) {
                    try await owner.loginRequired(at: url, scope: request.scope, sentCookie: sessionCookie)
                }
            }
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
