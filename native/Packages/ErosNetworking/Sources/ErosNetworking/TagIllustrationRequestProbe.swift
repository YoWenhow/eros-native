import ErosCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

// Explicitly enabled for the three publicly hosted neutral Test17 samples. The
// compiled values are exact URL digests, in ordinary, R18, then R18G order.
final class TagIllustrationRequestProbe: Sendable {
    private static let launchArgument = "--phase7-tag-image-counts"
    private static let sampleDigests = [
        "84595529452515a231f50cfdb32108efa8ef144c04aafe83987c08d12bbd457f",
        "786e4981fe9886ca8239c0d55b980552e9920dc0334bef5fc4396dd19716cb3b",
        "463ca1d02635b0e49029ef64cb590f9bb635fadb675395bd8aab9a1303869317",
    ]
    private static let isRequested = requested(arguments: ProcessInfo.processInfo.arguments)
    private static let processProbe: TagIllustrationRequestProbe? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = caches.appending(path: "ErosDiagnostics/P704", directoryHint: .isDirectory)
        let receipt = directory.appending(path: "\(UUID().uuidString).json", directoryHint: .notDirectory)
        return try? TagIllustrationRequestProbe(receipt: receipt, sampleDigests: sampleDigests)
    }()

    private struct Sample: Encodable, Sendable {
        let sample: Int
        var count = 0
        var statusCounts: [String: Int] = [:]
    }

    private let receipt: URL
    private let digests: [String]
    private let samples: Mutex<[Sample]>

    static func requested(arguments: [String]) -> Bool {
        arguments.filter { $0 == launchArgument }.count == 1
    }

    static func matching(_ url: URL) -> TagIllustrationRequestProbe? {
        guard isRequested, sampleDigests.contains(digest(url)) else { return nil }
        return processProbe
    }

    init(receipt: URL, sampleDigests: [String]) throws {
        self.receipt = receipt
        self.digests = sampleDigests
        let empty = sampleDigests.indices.map { Sample(sample: $0 + 1) }
        self.samples = Mutex(empty)
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.write(empty, to: receipt)
    }

    func collect(_ metrics: URLSessionTaskMetrics) {
        for transaction in metrics.transactionMetrics {
            let status = (transaction.response as? HTTPURLResponse)?.statusCode
            record(url: transaction.request.url, method: transaction.request.httpMethod,
                   fetchType: transaction.resourceFetchType,
                   requested: transaction.requestStartDate != nil || status != nil, status: status)
        }
    }

    func record(url: URL?, method: String?, fetchType: URLSessionTaskMetrics.ResourceFetchType,
                requested: Bool, status: Int?) {
        guard fetchType == .networkLoad, method == "GET", requested,
              let url, let index = digests.firstIndex(of: Self.digest(url)) else { return }
        samples.withLock { samples in
            samples[index].count += 1
            samples[index].statusCounts[status.map(String.init) ?? "noResponse", default: 0] += 1
            do {
                try Self.write(samples, to: receipt)
            } catch {
                // A stale receipt could otherwise be mistaken for a zero increment.
                try? FileManager.default.removeItem(at: receipt)
            }
        }
    }

    private static func digest(_ url: URL) -> String {
        TranslationDigest.sha256(Data(url.absoluteString.utf8))
    }

    private static func write(_ samples: [Sample], to receipt: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(samples).write(to: receipt, options: .atomic)
    }
}
