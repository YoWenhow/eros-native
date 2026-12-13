import ErosCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum TagIllustrationFetcher {
    public static let maximumBytes = 8 * 1024 * 1024

    public static func image(_ initial: URL) async throws -> Data {
        let mimeTypes: Set = ["image/png", "image/jpeg", "image/webp", "image/gif", "image/avif"]
        var url = initial
        for hop in 0...2 {
            try Task.checkCancellation()
            guard TagIllustration.permits(url) else { throw AppError.accessDenied }
            let response = try await PublicDataReceiver.get(request: url, maximumBytes: maximumBytes,
                configuration: .ephemeral, headers: ["Accept": mimeTypes.sorted().joined(separator: ", ")],
                illustrationProbe: TagIllustrationRequestProbe.matching(url))
            guard TagIllustration.permits(response.url) else { throw AppError.accessDenied }
            if [301, 302, 303, 307, 308].contains(response.status), hop < 2,
               let location = response.header("Location"), let next = URL(string: location, relativeTo: url)?.absoluteURL {
                url = next
                continue
            }
            let type = response.header("Content-Type")?.split(separator: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard response.status == 200, let type, mimeTypes.contains(type), !response.body.isEmpty else {
                throw AppError.unsupportedContent
            }
            return response.body
        }
        throw AppError.accessDenied
    }
}
