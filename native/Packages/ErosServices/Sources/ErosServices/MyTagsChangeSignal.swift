import ErosCore

public actor MyTagsChangeSignal {
    private var revisions: [AccountID: UInt64] = [:]
    private let pageCache: PageCache?

    public init(pageCache: PageCache? = nil) { self.pageCache = pageCache }
    public func revision(scope: StorageScope) -> UInt64 { revisions[scope.accountID] ?? 0 }
    public func confirmed(scope: StorageScope) async {
        await pageCache?.invalidateLibrary(account: scope.accountID)
        revisions[scope.accountID, default: 0] += 1
    }
}
