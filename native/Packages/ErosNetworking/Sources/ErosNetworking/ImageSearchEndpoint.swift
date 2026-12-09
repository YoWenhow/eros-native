import Foundation
import ErosCore

public enum ImageSearchError: Error, Equatable, Sendable {
    case unsupportedFormat, tooLarge, outcomeUnknown
}

public struct ImageSearchUpload: Sendable {
    public static let maximumBytes = 10 * 1024 * 1024
    public let bytes: Data
    let format: Format

    enum Format: String, CaseIterable {
        case jpeg, png, webp
        var fileExtension: String { self == .jpeg ? "jpg" : rawValue }

        func matches(_ data: Data) -> Bool {
            switch self {
            case .jpeg:
                data.starts(with: [0xff, 0xd8, 0xff])
            case .png:
                data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
            case .webp:
                data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8)
            }
        }
    }

    public init(bytes: Data) throws {
        guard bytes.count <= Self.maximumBytes else { throw ImageSearchError.tooLarge }
        guard let format = Format.allCases.first(where: { $0.matches(bytes) }) else {
            throw ImageSearchError.unsupportedFormat
        }
        self.bytes = bytes
        self.format = format
    }
}

public enum ImageSearchEndpoint {
    public static let path = "/image_lookup.php"
    private static let contentType = "multipart/form-data; boundary="
    private static let boundaryPrefix = "ErosImage-"
    private static let imageNames: Set<String> = ["f_shash", "fs_from", "fs_similar", "fs_covers", "fs_exp"]
    private static let directions: Set<String> = ["next", "prev", "page"]
    private static let searchNames: Set<String> = [
        "f_cats", "f_sto", "f_sh", "f_sfl", "f_sfu", "f_sft", "f_sr", "f_srdd",
        "f_sp", "f_spf", "f_spt", "advsearch", "inline_set", "jump", "seek",
    ]

    public static func uploadURL(for site: Site) -> URL {
        let host = site == .eh ? "upload.e-hentai.org" : "upld.exhentai.org"
        return URL(string: "https://" + host + path)!
    }

    static func upload(_ image: ImageSearchUpload, scope: SessionScope) -> HTTPRequest {
        let boundary = boundaryPrefix + UUID().uuidString
        var body = Data(prefix(format: image.format, boundary: boundary).utf8)
        body.append(image.bytes)
        body.append(contentsOf: suffix(boundary: boundary).utf8)
        return HTTPRequest(id: UUID(), scope: scope, url: uploadURL(for: scope.storage.site), method: .post,
            headers: ["Accept": "text/html", "Content-Type": contentType + boundary], body: body)
    }

    static func validateUpload(_ request: HTTPRequest) throws {
        guard request.method == .post, let body = request.body,
              body.count <= ImageSearchUpload.maximumBytes + 1024,
              let type = request.headers.first(where: { $0.key.lowercased() == "content-type" })?.value,
              type.hasPrefix(contentType + boundaryPrefix) else { throw AppError.accessDenied }
        let boundary = String(type.dropFirst(contentType.count))
        guard UUID(uuidString: String(boundary.dropFirst(boundaryPrefix.count))) != nil else { throw AppError.accessDenied }
        let tail = suffix(boundary: boundary).utf8
        guard body.suffix(tail.count).elementsEqual(tail) else { throw AppError.accessDenied }
        for format in ImageSearchUpload.Format.allCases {
            let head = prefix(format: format, boundary: boundary).utf8
            guard body.starts(with: head) else { continue }
            let image = body.dropFirst(head.count).dropLast(tail.count)
            if image.count <= ImageSearchUpload.maximumBytes, format.matches(image) { return }
        }
        throw AppError.accessDenied
    }

    static func imageItems(at url: URL, scope: SessionScope, policy: NetworkPolicy) throws -> [URLQueryItem] {
        let items = try queryItems(at: url, scope: scope, policy: policy)
        guard items.allSatisfy({ imageNames.contains($0.name) }),
              let hash = items.first(where: { $0.name == "f_shash" })?.value,
              hash.range(of: #"^[a-fA-F0-9]{40}(?:;[a-fA-F0-9]{40})*$"#, options: .regularExpression) != nil else {
            throw AppError.parseMismatch
        }
        for item in items where item.name != "f_shash" && item.name != "fs_from" {
            guard let value = item.value, ["0", "1", "on", "off"].contains(value) else { throw AppError.parseMismatch }
        }
        return items
    }

    static func pageItems(at url: URL, matching image: [URLQueryItem], scope: SessionScope,
                          policy: NetworkPolicy) throws -> [URLQueryItem] {
        let items = try queryItems(at: url, scope: scope, policy: policy)
        guard items.allSatisfy({ directions.contains($0.name) || searchNames.contains($0.name) || image.contains($0) }) else {
            throw AppError.parseMismatch
        }
        let page = items.filter { directions.contains($0.name) }
        guard page.count == 1 else { throw AppError.parseMismatch }
        return page
    }

    static func isImageResultRead(_ request: HTTPRequest) -> Bool {
        request.method == .get && (request.url.path == "/" || request.url.path.isEmpty) &&
            (URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "f_shash" } ?? false)
    }

    public static func isCanonicalResultRedirect(from source: URL, to target: URL, scope: SessionScope,
                                                 policy: NetworkPolicy) -> Bool {
        guard let sourceItems = try? queryItems(at: source, scope: scope, policy: policy),
              let targetItems = try? queryItems(at: target, scope: scope, policy: policy),
              sourceItems.contains(URLQueryItem(name: "inline_set", value: "dm_l")) else { return false }
        // The gallery consumes the display parameter and redirects to the same search.
        return Set(targetItems) == Set(sourceItems.filter { $0.name != "inline_set" })
    }

    private static func queryItems(at url: URL, scope: SessionScope, policy: NetworkPolicy) throws -> [URLQueryItem] {
        try policy.validate(url, scope: scope)
        guard url.host?.lowercased() == policy.parsing.host(for: scope.storage.site),
              url.path == "/" || url.path.isEmpty, url.absoluteString.utf8.count <= 8192,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              Set(items.map(\.name)).count == items.count,
              items.allSatisfy({ item in
                  guard let value = item.value else { return false }
                  return value.rangeOfCharacter(from: .controlCharacters) == nil
              }) else { throw AppError.accessDenied }
        return items
    }

    private static func prefix(format: ImageSearchUpload.Format, boundary: String) -> String {
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"sfile\"; filename=\"search.\(format.fileExtension)\"\r\n" +
            "Content-Type: image/\(format.rawValue)\r\n\r\n"
    }

    private static func suffix(boundary: String) -> String {
        "\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"f_sfile\"\r\n\r\nFile Search" +
            "\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"fs_similar\"\r\n\r\non" +
            "\r\n--\(boundary)--\r\n"
    }
}
