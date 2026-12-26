import Foundation

/// A stable diagnostic code formed from application literals or bounded protocol numbers.
public struct AppDiagnosticCode: Sendable, Equatable {
    public let value: String

    public init(_ fixed: StaticString) {
        value = String(describing: fixed)
    }

    private init(value: String) {
        self.value = value
    }

    public static func from(_ error: any Error) -> Self {
        if let reader = error as? ReaderAccessFailure { return Self(value: reader.stage.rawValue) }
        if error is CancellationError { return Self("CANCELLED") }
        guard let error = error as? AppError else { return Self("OPERATION_FAILED") }
        switch error {
        case .transport(let code): return numeric("NETWORK_", code)
        case .httpStatus(let status): return numeric("HTTP_", status)
        case .authenticationRequired: return Self("AUTH_REQUIRED")
        case .accessDenied: return Self("ACCESS_DENIED")
        case .rateLimited: return Self("RATE_LIMITED")
        case .quotaExceeded: return Self("QUOTA_EXCEEDED")
        case .parseMismatch: return Self("PARSE_MISMATCH")
        case .imageExpired: return Self("IMAGE_EXPIRED")
        case .storageFull: return Self("STORAGE_FULL")
        case .cancelled: return Self("CANCELLED")
        case .unsupportedContent: return Self("UNSUPPORTED_CONTENT")
        case .invalidInput: return Self("INVALID_INPUT")
        case .scopeMismatch: return Self("SCOPE_MISMATCH")
        case .staleSession: return Self("STALE_SESSION")
        case .notFound: return Self("NOT_FOUND")
        case .originalUnavailable: return Self("ORIGINAL_UNAVAILABLE")
        case .originalOutcomeUnknown: return Self("ORIGINAL_OUTCOME_UNKNOWN")
        case .gallerySite(let reason):
            switch reason {
            case .contentWarning: return Self("GALLERY_CONTENT_WARNING")
            case .removed: return Self("GALLERY_REMOVED")
            case .copyrightRestricted: return Self("GALLERY_COPYRIGHT_RESTRICTED")
            case .emptyResponse: return Self("GALLERY_EMPTY_RESPONSE")
            case .ipRestricted: return Self("GALLERY_IP_RESTRICTED")
            case .browserChallenge: return Self("GALLERY_BROWSER_CHALLENGE")
            case .serverError: return Self("GALLERY_SERVER_ERROR")
            case .searchWarning: return Self("SEARCH_WARNING")
            case .noWatchedTags: return Self("SEARCH_WATCHED_EMPTY")
            }
        }
    }

    public static func readerLoad(_ error: AppError) -> Self {
        switch error {
        case .transport(let code): return numeric("R_NETWORK_", code)
        case .httpStatus(let status): return numeric("R_HTTP_", status)
        case .accessDenied: return Self("R_FETCH_DENIED")
        case .parseMismatch: return Self("R_PARSE")
        case .imageExpired: return Self("R_EXPIRED")
        case .unsupportedContent: return Self("R_FORMAT_OR_SIZE")
        default: return Self("R_LOAD")
        }
    }

    /// Recognize codes already shown by the reader and preview UI without accepting arbitrary text.
    public static func existingReaderCode(_ code: String) -> Self? {
        if readerCodes.contains(code) { return Self(value: code) }
        for prefix in ["R_NETWORK_", "R_HTTP_", "P_NETWORK_", "P_HTTP_"] where code.hasPrefix(prefix) {
            guard let numericValue = Int(code.dropFirst(prefix.count)) else { return nil }
            let candidate = numeric(prefix, numericValue)
            return candidate.value == code ? candidate : nil
        }
        return nil
    }

    private static func numeric(_ prefix: String, _ code: Int) -> Self {
        guard (-100_000...100_000).contains(code) else { return Self("PROTOCOL_CODE_OUT_OF_RANGE") }
        return Self(value: prefix + String(code))
    }

    private static let readerCodes: Set<String> = [
        "R_MEDIA_ADDRESS", "R_MEDIA_REDIRECT_ADDRESS", "R_MEDIA_REDIRECT_HOST", "R_MEDIA_REDIRECT_LIMIT",
        "R_MEDIA_DENIED", "R_PAGE_DENIED", "R_HTML_DOCUMENT", "R_HTML_IDENTITY", "R_HTML_GALLERY",
        "R_HTML_PAGE", "R_HTML_DIMENSIONS", "R_HTML_MEDIA", "R_HTML_EXTRAS", "R_API_STRUCTURE",
        "R_DECODE_SOURCE", "R_DECODE_INCOMPLETE", "R_DECODE_DIMENSIONS", "R_DECODE_PIXELS",
        "R_IMAGE_RULE_CHECK", "R_RESPONSE_FORMAT_OR_LIMIT", "R_FETCH_DENIED", "R_EXPIRED",
        "R_PARSE", "R_FORMAT_OR_SIZE", "R_LOAD", "R_PROGRESS_WRITE",
        "P_FETCH_DENIED", "P_FETCH_EXPIRED", "P_FORMAT_OR_SIZE", "P_CROP",
        "P_SESSION", "P_FETCH_FAILED",
    ]
}

public enum AppOperationOutcome: Sendable {
    case succeeded
    case cancelled
    case recovered(AppDiagnosticCode)
    case failed(AppDiagnosticCode)
    case unknown(AppDiagnosticCode)

    fileprivate var severity: AppLogLevel {
        switch self {
        case .succeeded: .info
        case .cancelled: .debug
        case .recovered: .warn
        case .failed, .unknown: .error
        }
    }

    fileprivate var label: StaticString {
        switch self {
        case .succeeded: "succeeded"
        case .cancelled: "cancelled"
        case .recovered: "recovered"
        case .failed: "failed"
        case .unknown: "unknown"
        }
    }

    fileprivate var code: AppDiagnosticCode? {
        switch self {
        case .succeeded, .cancelled: nil
        case .recovered(let code), .failed(let code), .unknown(let code): code
        }
    }

    public static func ended(with error: any Error) -> Self {
        if error is CancellationError { return .cancelled }
        if let appError = error as? AppError, [.cancelled, .staleSession].contains(appError) { return .cancelled }
        return .failed(.from(error))
    }
}

extension AppLog {
    public nonisolated func scheduleOperation(area: StaticString, phase: StaticString, outcome: AppOperationOutcome,
                                              request: UUID? = nil) {
        Task { await recordOperation(area: area, phase: phase, outcome: outcome, request: request) }
    }

    public func recordOperation(area: StaticString, phase: StaticString, outcome: AppOperationOutcome,
                                request: UUID? = nil) {
        var fields: [AppLogField: AppLogValue] = [.area: .label(area), .phase: .label(phase), .outcome: .label(outcome.label)]
        if let code = outcome.code { fields[.code] = .code(code) }
        record(.businessOperation, level: outcome.severity, request: request, fields: fields)
    }
}
