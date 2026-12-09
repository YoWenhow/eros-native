import ErosCore
import ErosNetworking

public struct ImageSearchService: Sendable {
    private let client: HTTPClient
    private let sessions: SessionGuard

    public init(client: HTTPClient, sessions: any SessionProvider) {
        self.client = client
        self.sessions = SessionGuard(provider: sessions)
    }

    public func search(_ image: ImageSearchUpload, scope: SessionScope) async throws -> GalleryImageSearch {
        try await sessions.checkNetwork(scope)
        let builder = EndpointBuilder(policy: client.classifier.policy)
        let upload = try builder.imageSearchUpload(image, scope: scope)
        do {
            let response = try await client.send(upload, expecting: .imageSearchRedirect, allowsRetries: false)
            try await sessions.checkNetwork(scope)
            return try builder.imageSearchResult(response, scope: scope)
        } catch let error as AppError {
            switch error {
            case .transport, .parseMismatch: throw ImageSearchError.outcomeUnknown
            case .httpStatus(let code) where (200...399).contains(code) || code >= 500:
                throw ImageSearchError.outcomeUnknown
            default: throw error
            }
        }
    }
}
