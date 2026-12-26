import Foundation

public enum ReaderAnimation: Sendable {
    case gif, webP
    public init?(data: Data, count: Int, width: Int, height: Int) {
        guard (2...2000).contains(count), data.count <= 16 * 1024 * 1024,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 3_000_000 else { return nil }
        if data.starts(with: "GIF89a".utf8) || data.starts(with: "GIF87a".utf8) { self = .gif }
        else if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WEBP".utf8) { self = .webP }
        else { return nil }
    }

    public static func delay(_ seconds: Double?) -> Duration {
        guard let seconds, seconds.isFinite, seconds > 0, seconds <= 3600 else { return .milliseconds(100) }
        return .seconds(max(0.02, seconds))
    }

    public func repetitions(_ loops: Int?) -> Int? {
        guard let loops else { return 1 }
        if loops == 0 { return nil }
        guard (1...65535).contains(loops) else { return 1 }
        return self == .gif ? loops + 1 : loops
    }
}
