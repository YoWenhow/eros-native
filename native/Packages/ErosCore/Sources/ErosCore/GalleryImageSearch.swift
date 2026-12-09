import Foundation

/// A temporary result address obtained from one file-search upload.
public struct GalleryImageSearch: Codable, Equatable, Sendable {
    public let scope: SessionScope
    public let location: SensitiveText

    public init(scope: SessionScope, location: SensitiveText) {
        self.scope = scope
        self.location = location
    }
}
