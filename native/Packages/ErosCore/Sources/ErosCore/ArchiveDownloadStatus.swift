/// The stored jobs for the two archive variants of one owner and gallery.
public struct ArchiveDownloadStatus: Equatable, Sendable {
    public enum Indicator: Equatable, Sendable {
        case idle, active, completed, needsAttention

        public var actionTitle: String {
            switch self {
            case .idle, .needsAttention: "归档下载"
            case .active: "归档中"
            case .completed: "已归档"
            }
        }
    }

    public let display: DownloadJobState?
    public let original: DownloadJobState?

    public init(display: DownloadJobState? = nil, original: DownloadJobState? = nil) {
        self.display = display
        self.original = original
    }

    private var states: [DownloadJobState] { [display, original].compactMap { $0 } }

    public var activeCount: Int {
        states.count { state in
            switch state {
            case .queued, .resolving, .downloading, .waitingForNetwork: true
            default: false
            }
        }
    }

    public var completedCount: Int { states.count { $0 == .completed } }
    public var needsAttentionCount: Int { states.count - activeCount - completedCount }

    public var indicator: Indicator {
        if activeCount > 0 { return .active }
        if needsAttentionCount > 0 { return .needsAttention }
        if completedCount > 0 { return .completed }
        return .idle
    }
}
