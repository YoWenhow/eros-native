import ErosCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ErosNetworking

final class TagIllustrationRequestProbeTests: XCTestCase {
    func testRequiresExactlyOneExplicitLaunchArgument() {
        let argument = "--phase7-tag-image-counts"
        XCTAssertFalse(TagIllustrationRequestProbe.requested(arguments: ["ErosNative"]))
        XCTAssertFalse(TagIllustrationRequestProbe.requested(arguments: ["ErosNative", "\(argument)=1"]))
        XCTAssertFalse(TagIllustrationRequestProbe.requested(arguments: ["ErosNative", argument, argument]))
        XCTAssertTrue(TagIllustrationRequestProbe.requested(arguments: ["ErosNative", argument]))
    }

    func testCountsOnlyExactNetworkGETsAndWritesAnonymousTotals() throws {
        struct Summary: Decodable, Equatable {
            let sample: Int
            let count: Int
            let statusCounts: [String: Int]
        }

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let receipt = directory.appending(path: "counts.json")
        let targets = ["general", "restricted", "restricted-explicit"].map {
            URL(string: "https://images.example.invalid/\($0).png")!
        }
        let probe = try TagIllustrationRequestProbe(receipt: receipt, sampleDigests: targets.map {
            TranslationDigest.sha256(Data($0.absoluteString.utf8))
        })

        func read() throws -> [Summary] {
            try JSONDecoder().decode([Summary].self, from: Data(contentsOf: receipt))
        }

        XCTAssertEqual(try read(), (1...3).map { Summary(sample: $0, count: 0, statusCounts: [:]) })
        probe.record(url: targets[0], method: "GET", fetchType: .networkLoad, requested: true, status: 200)
        probe.record(url: targets[0], method: "GET", fetchType: .networkLoad, requested: true, status: 200)
        probe.record(url: targets[1], method: "POST", fetchType: .networkLoad, requested: true, status: 200)
        probe.record(url: targets[1], method: "GET", fetchType: .localCache, requested: true, status: 200)
        probe.record(url: targets[1], method: "GET", fetchType: .networkLoad, requested: false, status: nil)
        let differentQuery = URL(string: targets[1].absoluteString + "?different=1")
        probe.record(url: differentQuery, method: "GET", fetchType: .networkLoad, requested: true, status: 200)
        probe.record(url: targets[2], method: "GET", fetchType: .networkLoad, requested: true, status: 500)
        probe.record(url: targets[2], method: "GET", fetchType: .networkLoad, requested: true, status: nil)

        XCTAssertEqual(try read(), [
            Summary(sample: 1, count: 2, statusCounts: ["200": 2]),
            Summary(sample: 2, count: 0, statusCounts: [:]),
            Summary(sample: 3, count: 2, statusCounts: ["500": 1, "noResponse": 1]),
        ])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [[String: Any]])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys) == ["sample", "count", "statusCounts"] })
        XCTAssertFalse(try String(contentsOf: receipt, encoding: .utf8).contains("images.example.invalid"))
    }
}
