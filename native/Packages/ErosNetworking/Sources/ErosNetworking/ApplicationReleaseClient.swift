import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ErosCore

public enum ApplicationReleaseComparison: Equatable, Sendable {
    case current
    case installedBuildIsNewer
    case updateAvailable(build: Int, page: URL)
}

public enum ApplicationReleaseCheckError: Error, Equatable, Sendable {
    case invalidInstalledBuild
    case noOfficialRelease
    case rateLimited
    case offline
    case networkUnavailable
    case unexpectedRedirect
    case invalidRelease
    case httpStatus(Int)
}

public struct ApplicationReleaseClient: Sendable {
    public static let repository = URL(string: "https://github.com/YoWenhow/Ehako")!
    // Query the verified repository ID directly. A renamed or reused slug cannot redirect the request.
    static let endpoint = URL(string: "https://api.github.com/repositories/1450887509/releases/latest")!
    static let releasePages = [repository.absoluteString, "https://github.com/YoWenhow/eros-native"]
    private static let maximumBytes = 1_048_576
    private let configuration: URLSessionConfiguration

    public init() { configuration = .ephemeral }
    init(configuration: URLSessionConfiguration) { self.configuration = configuration }

    public func check(installedBuild: String?) async throws -> ApplicationReleaseComparison {
        guard let installedBuild, let build = Self.decimalBuild(installedBuild)
        else { throw ApplicationReleaseCheckError.invalidInstalledBuild }

        let response: PublicDataResponse
        do {
            response = try await PublicDataReceiver.get(request: Self.endpoint, maximumBytes: Self.maximumBytes,
                configuration: configuration,
                headers: ["Accept": "application/vnd.github+json", "User-Agent": "Ehako-UpdateCheck"])
        } catch AppError.unsupportedContent {
            throw ApplicationReleaseCheckError.invalidRelease
        } catch AppError.transport(let code) {
            if code == URLError.notConnectedToInternet.rawValue { throw ApplicationReleaseCheckError.offline }
            throw ApplicationReleaseCheckError.networkUnavailable
        }
        return try Self.compare(response, installedBuild: build)
    }

    static func compare(_ response: PublicDataResponse, installedBuild: Int) throws -> ApplicationReleaseComparison {
        guard response.url == endpoint else { throw ApplicationReleaseCheckError.unexpectedRedirect }
        switch response.status {
        case 200: break
        case 300..<400: throw ApplicationReleaseCheckError.unexpectedRedirect
        case 404: throw ApplicationReleaseCheckError.noOfficialRelease
        case 429: throw ApplicationReleaseCheckError.rateLimited
        case 403 where response.header("x-ratelimit-remaining") == "0" || response.header("retry-after") != nil:
            throw ApplicationReleaseCheckError.rateLimited
        default: throw ApplicationReleaseCheckError.httpStatus(response.status)
        }

        guard let release = try? JSONDecoder().decode(Release.self, from: response.body)
        else { throw ApplicationReleaseCheckError.invalidRelease }
        guard !release.draft, !release.prerelease else { throw ApplicationReleaseCheckError.noOfficialRelease }
        guard release.tag.hasPrefix("build"), let build = decimalBuild(String(release.tag.dropFirst("build".count))),
              release.tag == "build" + String(build),
              releasePages.contains(where: { release.page == $0 + "/releases/tag/" + release.tag }),
              let page = URL(string: release.page)
        else { throw ApplicationReleaseCheckError.invalidRelease }

        if build == installedBuild { return .current }
        if build < installedBuild { return .installedBuildIsNewer }
        return .updateAvailable(build: build, page: page)
    }

    private static func decimalBuild(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let build = Int(value), build > 0 else { return nil }
        return build
    }

    private struct Release: Decodable {
        let tag: String
        let page: String
        let draft: Bool
        let prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tag = "tag_name"
            case page = "html_url"
            case draft, prerelease
        }
    }
}
