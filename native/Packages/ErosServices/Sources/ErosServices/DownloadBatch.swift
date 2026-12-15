import Foundation
import ErosCore
import ErosPersistence

public enum DownloadBatchAction: Sendable, CaseIterable { case resume, pause, cancel }

public struct DownloadBatchCandidate: Equatable, Sendable {
    let id: UUID
    let storage: StorageScope
    let generation: UInt64
    let state: DownloadJobState
    let source: DownloadSourceKind
    let actions: Set<DownloadBatchAction>

    static func pageActions(state: DownloadJobState, failures: [AppError], session: SessionState?) -> Set<DownloadBatchAction> {
        guard state != .completed else { return [] }
        var result: Set<DownloadBatchAction> = state == .cancelled ? [] : [.cancel]
        if DownloadStateMachine.restartable(state) { result.insert(.pause); return result }
        guard let session, session.permitsNetwork, session.authentication != .needsVerification,
              state != .authenticationRequired || session.authentication == .authenticated,
              state != .failed || !failures.isEmpty else { return result }
        for error in failures {
            switch error {
            case .transport, .imageExpired, .cancelled: break
            case .httpStatus(let code) where (500...599).contains(code): break
            case .authenticationRequired where session.authentication == .authenticated: break
            default: return result
            }
        }
        result.insert(.resume)
        return result
    }

    static func archiveActions(state: DownloadJobState, operation: ArchiveOperation?,
                               session: SessionState?, running: Bool) -> Set<DownloadBatchAction> {
        guard let operation, operation.purchaseAttempted, operation.downloadJobID != nil,
              operation.failure == nil, state != .completed, state != .cancelled else { return [] }
        if DownloadStateMachine.restartable(state) {
            return [.ready, .transferring, .verifying, .extracting, .paused].contains(operation.state) ? [.pause] : []
        }
        guard !running, let session, session.permitsNetwork, session.authentication == .authenticated,
              [.paused, .ready].contains(operation.state) else { return [] }
        if let issue = operation.transferIssue {
            guard [.network, .interrupted, .sessionChanged].contains(issue.reason) else { return [] }
        } else if state == .failed { return [] }
        return [.resume]
    }
}

public struct DownloadBatchResult: Equatable, Sendable {
    public internal(set) var succeeded = 0
    public internal(set) var skipped = 0
    public internal(set) var failed = 0
}

enum DownloadBatchSkip: Error { case changed }

public protocol DownloadBatchControlling: DownloadLibraryControlling {
    func candidates(scope: SessionScope) async throws -> [UUID: DownloadBatchCandidate]
    func apply(_ action: DownloadBatchAction, candidate: DownloadBatchCandidate, scope: SessionScope) async throws -> Bool
}

extension DownloadCoordinator: DownloadBatchControlling {}
