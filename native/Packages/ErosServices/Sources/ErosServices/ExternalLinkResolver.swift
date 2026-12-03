import Foundation
import ErosCore
import ErosNetworking

public struct ExternalLinkResolver: Sendable {
    public struct ReadSource: Sendable {
        public let resolver: ExternalLinkResolver
        public let scope: SessionScope

        public init(resolver: ExternalLinkResolver, scope: SessionScope) {
            self.resolver = resolver
            self.scope = scope
        }
    }

    public let client: HTTPClient
    public let sessions: any SessionProvider
    public init(client: HTTPClient, sessions: any SessionProvider) { self.client = client; self.sessions = sessions }
    /// Link entry points open a detail; image-page position is never a reader/history command.
    public func resolveDetail(_ target:ExternalLinkTarget,scope:SessionScope) async throws -> GalleryRequest {
        let (reference,_)=try await resolve(target,scope:scope)
        return try GalleryRequest(reference:reference,scope:scope)
    }
    public func resolve(_ target: ExternalLinkTarget, scope: SessionScope) async throws -> (GalleryReference, PageIndex?) {
        try await resolve(target, scope: scope, retryReads: true)
    }

    /// Open a detail with the active site's identity. A different host may
    /// prove which gallery an image belongs to without supplying the detail's permissions.
    public func resolveActiveDetail(
        _ target: ExternalLinkTarget, scope: SessionScope,
        preferredEH: @Sendable () async throws -> ReadSource?,
        sourceSite: @Sendable (Site) async throws -> ReadSource?
    ) async throws -> GalleryRequest {
        let guarder = SessionGuard(provider: sessions)
        try await guarder.checkNetwork(scope)
        let reference: GalleryReference
        switch target {
        case .gallery(let gallery):
            reference = gallery
        case .image(_, _, _, let url):
            guard try ExternalLinkParser.parse(url.absoluteString) == target else { throw AppError.accessDenied }
            let preferred = scope.storage.site == .ex ? try await preferredEH() : nil
            reference = try await resolveActiveImage(url, source: target.site, scope: scope,
                                                        preferred: preferred, sourceSite: sourceSite)
        }
        try await guarder.checkNetwork(scope)
        let key = GalleryKey(site: scope.storage.site, galleryID: reference.key.galleryID)
        return try GalleryRequest(reference: GalleryReference(key: key, token: reference.token), scope: scope)
    }

    private func resolveActiveImage(
        _ url: URL, source site: Site, scope: SessionScope, preferred: ReadSource?,
        sourceSite: @Sendable (Site) async throws -> ReadSource?
    ) async throws -> GalleryReference {
        let guarder = SessionGuard(provider: sessions)
        if let preferred {
            try await guarder.checkNetwork(scope)
            do { return try await readImageLink(url, on: .eh, source: preferred, origin: scope) }
            catch let error as AppError where Self.imageLinkMayBeUnavailable(error) {}
        }

        try await guarder.checkNetwork(scope)
        do {
            return try await readImageLink(url, on: scope.storage.site,
                                           source: ReadSource(resolver: self, scope: scope), origin: scope)
        } catch let error as AppError where Self.imageLinkMayBeUnavailable(error) {
            guard site != scope.storage.site, preferred?.scope.storage.site != site else { throw error }
            try await guarder.checkNetwork(scope)
            guard let source = try await sourceSite(site) else { throw error }
            try await guarder.checkNetwork(scope)
            return try await readImageLink(url, on: site, source: source, origin: scope)
        }
    }

    private func readImageLink(_ url: URL, on site: Site, source: ReadSource, origin: SessionScope) async throws -> GalleryReference {
        guard source.scope.storage.site == site, source.scope.storage.accountID == origin.storage.accountID else {
            throw AppError.scopeMismatch
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw AppError.invalidInput }
        parts.host = site == .eh ? "e-hentai.org" : "exhentai.org"
        guard let address = parts.url else { throw AppError.invalidInput }
        let target = try ExternalLinkParser.parse(address.absoluteString)
        let (reference, _) = try await source.resolver.resolve(target, scope: source.scope, retryReads: false)
        return reference
    }

    private static func imageLinkMayBeUnavailable(_ error: AppError) -> Bool {
        switch error {
        case .notFound, .httpStatus(404), .httpStatus(410), .accessDenied, .authenticationRequired, .parseMismatch, .gallerySite:
            true
        default:
            false
        }
    }

    private func resolve(_ target: ExternalLinkTarget, scope: SessionScope, retryReads: Bool) async throws -> (GalleryReference, PageIndex?) {
        let guarder = SessionGuard(provider: sessions)
        guard target.site == scope.storage.site else { throw AppError.scopeMismatch }
        switch target {
        case .gallery(let reference):
            try await guarder.check(scope)
            return (reference, nil)
        case .image(_, _, let index, let url):
            try await guarder.checkNetwork(scope)
            guard try ExternalLinkParser.parse(url.absoluteString) == target else { throw AppError.accessDenied }
            let request = HTTPRequest(id: UUID(), scope: scope, url: url, method: .get, headers: ["Accept": "text/html"])
            let response = try await client.send(request, expecting: .html, allowsRetries: retryReads)
            try await guarder.checkNetwork(scope)
            return (try ExternalLinkParser.gallery(from: response, target: target), index)
        }
    }
}
