import Foundation
import Testing
import ErosCore
import ErosPersistence
@testable import ErosServices
import ZIPFoundation

struct CBZTests {
    static let images = [
        Data(base64Encoded: "R0lGODlhBAAEAPcfAAAAACQAAEgAAGwAAJAAALQAANgAAPwAAAAkACQkAEgkAGwkAJAkALQkANgkAPwkAABIACRIAEhIAGxIAJBIALRIANhIAPxIAABsACRsAEhsAGxsAJBsALRsANhsAPxsAACQACSQAEiQAGyQAJCQALSQANiQAPyQAAC0ACS0AEi0AGy0AJC0ALS0ANi0APy0AADYACTYAEjYAGzYAJDYALTYANjYAPzYAAD8ACT8AEj8AGz8AJD8ALT8ANj8APz8AAAAVSQAVUgAVWwAVZAAVbQAVdgAVfwAVQAkVSQkVUgkVWwkVZAkVbQkVdgkVfwkVQBIVSRIVUhIVWxIVZBIVbRIVdhIVfxIVQBsVSRsVUhsVWxsVZBsVbRsVdhsVfxsVQCQVSSQVUiQVWyQVZCQVbSQVdiQVfyQVQC0VSS0VUi0VWy0VZC0VbS0Vdi0Vfy0VQDYVSTYVUjYVWzYVZDYVbTYVdjYVfzYVQD8VST8VUj8VWz8VZD8VbT8Vdj8Vfz8VQAAqiQAqkgAqmwAqpAAqrQAqtgAqvwAqgAkqiQkqkgkqmwkqpAkqrQkqtgkqvwkqgBIqiRIqkhIqmxIqpBIqrRIqthIqvxIqgBsqiRsqkhsqmxsqpBsqrRsqthsqvxsqgCQqiSQqkiQqmyQqpCQqrSQqtiQqvyQqgC0qiS0qki0qmy0qpC0qrS0qti0qvy0qgDYqiTYqkjYqmzYqpDYqrTYqtjYqvzYqgD8qiT8qkj8qmz8qpD8qrT8qtj8qvz8qgAA/yQA/0gA/2wA/5AA/7QA/9gA//wA/wAk/yQk/0gk/2wk/5Ak/7Qk/9gk//wk/wBI/yRI/0hI/2xI/5BI/7RI/9hI//xI/wBs/yRs/0hs/2xs/5Bs/7Rs/9hs//xs/wCQ/ySQ/0iQ/2yQ/5CQ/7SQ/9iQ//yQ/wC0/yS0/0i0/2y0/5C0/7S0/9i0//y0/wDY/yTY/0jY/2zY/5DY/7TY/9jY//zY/wD8/yT8/0j8/2z8/5D8/7T8/9j8//z8/yH/C05FVFNDQVBFMi4wAwEAAAAh+QQECgAfACwAAAAABAAEAAAICgAPCBxIsOCBgAAAIfkEBQoAAAAsAAAAAAQABAAACAwAwWETOHCgQIIHAwIAIfkEBQoAAAAsAAAAAAQABAAACAoAfwgcSLDgj4AAADs=")!,
        Data(base64Encoded: "UklGRhoBAABXRUJQVlA4WAoAAAASAAAAAwAAAwAAQU5JTQYAAAD/////AABBTk1GSAAAAAAAAAAAAAMAAAMAAGQAAAJWUDggMAAAANABAJ0BKgQABAACADQloAJ0ugH4AAOwAP7wxAv/ILlhdcjX/yA/5Af8gP/48gAAAEFOTUZIAAAAAAAAAAAAAwAAAwAAZAAAAVZQOCAwAAAAFAIAnQEqBAAEAAAANCWgAnS6AfgB+AADyAD+6mX//aWQhXX/Qa/+vQ4XZX4eAAAAQU5NRk4AAAAAAAAAAAAAAAAAAABkAAAAQUxQSAIAAAAAAFZQOCAsAAAAlAEAnQEqAQABAAAANCWgAnS6AAOYAP743V//kcf/kcf/kcf/I4/UjDFzIAA=")!
    ]
    static func summary() throws -> GallerySummary {
        try GallerySummary(reference: GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(31)),
            token: SensitiveText("private-token")), title: "A & B", pageCount: NonnegativeCount(2))
    }

    @Test func multiChunkFileIdentityKeepsTheTailAndRejectsReplacement() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("pages.cbz")
        let stride = 512 * 1024
        var data = Data(repeating: 0x5A, count: 2 * stride)
        data[stride] = 0xC3
        try data.write(to: source)
        let aligned = try MediaFileIdentity(source)
        #expect(try aligned.digest(source) == DownloadStorageFiles.digest(data))
        data.append(0xEE)
        try data.write(to: source)
        let current = try MediaFileIdentity(source)
        #expect(try current.digest(source) == DownloadStorageFiles.digest(data))
        #expect(throws: AppError.staleSession) { try aligned.digest(source) }
        let replacement = folder.appendingPathComponent("replacement.cbz")
        try data.write(to: replacement)
        #expect(throws: AppError.staleSession) { try current.digest(replacement) }
    }

    @Test func repeatedColdAndRandomAccessDoesNotRescan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(DownloadCBZ.filename)
        defer { DownloadCBZ.evict(url); try? FileManager.default.removeItem(at: dir) }
        let count = 257
        for i in 0..<count { try Self.images[i % 2].write(to: dir.appendingPathComponent("\(i).img")) }
        let seal = try DownloadCBZ.write(to: url, count: count, info: DownloadGalleryInfo(summary: Self.summary())) {
            Self.images[$0 % 2]
        }
        let clock = ContinuousClock()
        for pass in 0..<3 {
            DownloadCBZ.evict(url)
            let start = DownloadCBZ.indexBuilds
            let cold = try clock.measure { _ = try DownloadCBZ.read(url, seal: seal, page: 256) }
            let order = (0..<count).map { ($0 * 61 + 7 * pass) % count }
            let loose = try clock.measure {
                for i in order {
                    let data = try DownloadStorageFiles.read(dir.appendingPathComponent("\(i).img"), limit: ImagePipeline.maximumBytes)
                    #expect(data == Self.images[i % 2])
                }
            }
            let packed = try clock.measure {
                for i in order {
                    let data = try DownloadCBZ.read(url, seal: seal, page: i)
                    #expect(data == Self.images[i % 2])
                }
            }
            #expect(DownloadCBZ.indexBuilds == start + 1)
            print("P12BENCH CBZ 257 pages, cold \(cold), shuffled loose \(loose), shuffled stored \(packed)")
        }
    }

    @Test func pagesAreStoredWithStableIndexAndRejectedAfterReplacement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(DownloadCBZ.filename)
        defer { DownloadCBZ.evict(url) }
        let seal = try DownloadCBZ.write(to: url, count: 2, info: DownloadGalleryInfo(summary: Self.summary())) { Self.images[$0] }
        let zip = try Archive(url: url, accessMode: .read)
        #expect(zip.map(\.path) == ["00000001.gif", "00000002.webp", "ComicInfo.xml"])
        let before = DownloadCBZ.indexBuilds
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let bytes = try DownloadCBZ.read(url, seal: seal, page: i % 2)
                    #expect(bytes == Self.images[i % 2])
                }
            }
            try await group.waitForAll()
        }
        #expect(DownloadCBZ.indexBuilds == before + 1)
        var damaged = try Data(contentsOf: url)
        damaged[78] ^= 1
        try damaged.write(to: url, options: .atomic)
        #expect(throws: AppError.self) { try DownloadCBZ.read(url, seal: seal, page: 1) }
    }
}
