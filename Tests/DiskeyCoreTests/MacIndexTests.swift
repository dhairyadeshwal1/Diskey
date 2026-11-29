import Foundation
import XCTest
@testable import DiskeyCore

final class MacIndexTests: XCTestCase {
    func testCleanupTotalsAcrossProfilesAndPackageCaches() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let folders = [
            "Library/Caches/Google/Chrome/Profile 2/Cache/Cache_Data",
            "Library/Caches/BraveSoftware/Brave-Browser/Default/Cache/Cache_Data",
            "Library/Caches/Homebrew/downloads", ".npm/_cacache",
            "Library/Caches/Google/Chrome/Profile 2/Login Data",
            "Library/Caches/Google/Chrome/Other/Cache/Cache_Data"
        ]
        for (i, path) in folders.enumerated() {
            let folder = home.appendingPathComponent(path)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: i + 1).write(to: folder.appendingPathComponent("sample"))
        }
        let fast = try SystemScan(home: home, sharedLibrary: home).discover(onlyCleanup: true) { _, _ in }
        var disk = MacIndex(root: home, home: home)
        try disk.scan { _, _ in }
        for report in [fast, disk.cleanup] {
            XCTAssertEqual(report.cleanupBytes, 10)
            XCTAssertEqual(report.candidates.map { $0.item.bytes }, [4, 3, 2, 1])
        }
        XCTAssertEqual(try disk.matches(.overview, limit: 1).items.first?.url.lastPathComponent, "Library")
        XCTAssertEqual(MacCommand("delete all"), .cleanup)
    }

    func testReportsUnreadableFoldersAndCancelsDuringTraversal() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let blocked = root.appendingPathComponent("Blocked")
        try files.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? files.removeItem(at: root)
        }
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        var index = MacIndex(root: root, home: root)
        try index.scan { _, _ in }
        XCTAssertTrue(index.limits.contains { $0.contains(blocked.path) })
        let item = try XCTUnwrap(index.matches(.search("Blocked"), limit: 1).items.first)
        XCTAssertTrue(item.incomplete)
        XCTAssertFalse(item.canTrash)

        let canceled = Task {
            var next = MacIndex(root: root, home: root)
            try next.scan { _, _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await canceled.value
            XCTFail("Traversal should stop after cancellation")
        } catch is CancellationError {}
    }

    func testWholeScanCommandsAndReviewedMove() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("Users/tester")
        let docs = home.appendingPathComponent("Documents")
        let cache = home.appendingPathComponent("Library/Caches/pip/wheels")
        let system = root.appendingPathComponent("System/Library")
        for folder in [docs, cache, system] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let note = docs.appendingPathComponent("YouTube notes.txt")
        let clip = docs.appendingPathComponent("YouTube clip.mov")
        for url in [note, clip, system.appendingPathComponent("YouTube service"), cache.appendingPathComponent("wheel")] {
            try Data([1, 2, 3]).write(to: url)
        }
        try files.createSymbolicLink(at: docs.appendingPathComponent("loop"), withDestinationURL: root)
        var scan = MacIndex(root: root, home: home)
        try scan.scan { _, _ in }
        XCTAssertEqual(scan.cleanup.candidates.map { $0.item.bytes }, [3])
        XCTAssertEqual(try scan.matches(.overview, limit: 100).items.map(\.bytes), [9, 3])
        XCTAssertEqual(MacCommand(" CLEAN  up my Mac "), .cleanup)
        let command = MacCommand("delete YouTube")
        let matches = try scan.matches(command, limit: 100).items
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(try scan.matches(command, limit: 1).total, 3)
        let protected = try XCTUnwrap(matches.first { $0.url.path.contains("/System/") })
        XCTAssertFalse(protected.canTrash)
        XCTAssertThrowsError(try scan.move(protected) { _ in XCTFail("System file selected") })
        let selected = try XCTUnwrap(matches.first { $0.url.path == note.path })
        XCTAssertTrue(selected.canTrash)
        let moved = root.appendingPathComponent("Moved")
        try scan.move(selected) { try files.moveItem(at: $0, to: moved) }
        XCTAssertTrue(files.fileExists(atPath: clip.path))
        XCTAssertEqual(try Data(contentsOf: moved), Data([1, 2, 3]))
        try Data([7]).write(to: note)
        XCTAssertThrowsError(try scan.move(selected) { _ in XCTFail("File replaced since scan") })
    }
}
