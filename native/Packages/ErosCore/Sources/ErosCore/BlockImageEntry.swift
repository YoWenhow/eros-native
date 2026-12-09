import Foundation

public struct BlockImageEntry: Codable, Equatable, Identifiable, Sendable {
    public static let currentAlgorithmVersion = 1
    public let id: UUID
    public let owner: AccountID
    public let algorithmVersion: Int
    public let digest: String
    public let perceptualHash: ImagePerceptualHash?
    public let note: String?
    public let createdAt: Date
    public init(id: UUID = UUID(), owner: AccountID, algorithmVersion: Int = 1, digest: String,
                perceptualHash: ImagePerceptualHash? = nil, note: String? = nil, createdAt: Date = Date()) throws {
        let digest = digest.lowercased()
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard algorithmVersion == Self.currentAlgorithmVersion, digest.count == 64,
              digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              (note?.utf8.count ?? 0) <= 1024, createdAt.timeIntervalSince1970.isFinite else { throw AppError.invalidInput }
        self.id = id; self.owner = owner; self.algorithmVersion = algorithmVersion
        self.digest = digest; self.perceptualHash = perceptualHash
        self.note = note?.isEmpty == false ? note : nil; self.createdAt = createdAt
    }
    private enum CodingKeys: String, CodingKey { case id, owner, algorithmVersion, digest, perceptualHash, note, createdAt }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(UUID.self, forKey: .id), owner: c.decode(AccountID.self, forKey: .owner),
            algorithmVersion: c.decode(Int.self, forKey: .algorithmVersion), digest: c.decode(String.self, forKey: .digest),
            perceptualHash: c.decodeIfPresent(ImagePerceptualHash.self, forKey: .perceptualHash),
            note: c.decodeIfPresent(String.self, forKey: .note), createdAt: c.decode(Date.self, forKey: .createdAt))
    }
}

public struct ImageBlockFingerprint: Hashable, Sendable {
    public let digest: String?
    public let perceptualHash: ImagePerceptualHash?

    public init(digest: String? = nil, perceptualHash: ImagePerceptualHash? = nil) {
        self.digest = digest
        self.perceptualHash = perceptualHash
    }
}

/// A snapshot of one owner's rules, shared by the page and thumbnail renderers.
public struct ImageBlockMatcher: Sendable {
    public let entries: [BlockImageEntry]
    private let exact: [String: BlockImageEntry]
    private let perceptual: [BlockImageEntry]

    public init(_ entries: [BlockImageEntry]) {
        self.entries = entries.sorted { $0.createdAt > $1.createdAt }
        exact = Dictionary(self.entries.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
        perceptual = self.entries.filter { $0.perceptualHash != nil }
    }

    public var hasPerceptualRules: Bool { !perceptual.isEmpty }

    public func match(_ fingerprint: ImageBlockFingerprint,
                      maximumDistance: Int = ImagePerceptualHash.distanceThreshold) -> BlockImageEntry? {
        if let digest = fingerprint.digest, let entry = exact[digest] { return entry }
        guard let hash = fingerprint.perceptualHash else { return nil }
        var closest: BlockImageEntry?
        var distanceLimit = maximumDistance
        for rule in perceptual {
            guard let stored = rule.perceptualHash else { continue }
            let distance = stored.distance(to: hash)
            if distance == 0 { return rule }
            if distance <= distanceLimit {
                closest = rule
                distanceLimit = distance - 1
            }
        }
        return closest
    }
}
