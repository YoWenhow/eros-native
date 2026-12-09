import Foundation
import ErosCore

public struct ClipboardLinkSnapshot:Sendable {
    public let text:String?
    public let changed:Bool
    let changeCount: Int?

    public init(text: String?, changed: Bool = false, changeCount: Int? = nil) {
        self.text = text
        self.changed = changed
        self.changeCount = changeCount
    }
}
@MainActor public protocol ClipboardLinkProvider {
    func snapshot() async -> ClipboardLinkSnapshot
}
@MainActor public struct ClipboardLinkReader {
    public init() {}
    public func read(provider:any ClipboardLinkProvider) async throws -> [GalleryLinkCandidate] {
        try await readSnapshot(provider: provider).candidates
    }

    func readSnapshot(provider: any ClipboardLinkProvider) async throws
        -> (candidates: [GalleryLinkCandidate], changeCount: Int?) {
        try Task.checkCancellation()
        let snapshot=await provider.snapshot()
        try Task.checkCancellation()
        guard !snapshot.changed else{throw ClipboardLinkError.changed}
        guard let text=snapshot.text else{throw ClipboardLinkError.unavailable}
        return (try ClipboardLinkCandidates.parse(text), snapshot.changeCount)
    }
}
