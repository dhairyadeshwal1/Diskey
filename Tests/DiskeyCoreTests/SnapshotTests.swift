import XCTest
@testable import DiskeyCore

final class SnapshotTests: XCTestCase {
    private let files = FileManager.default

    private func fixture() throws -> URL {
        let path = realpath(files.temporaryDirectory.path, nil)!
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root.appendingPathComponent("Keep/Inner"), withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent("Busy"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: root.appendingPathComponent("Keep/Inner/a.bin"))
        try Data(count: 10).write(to: root.appendingPathComponent("Busy/b.bin"))
        try Data(count: 1).write(to: root.appendingPathComponent("top.bin"))
        return root
    }

    private func shape(_ item: ScanItem) -> String {
        "\(item.name):\(item.bytes):\(item.isIncomplete)[\(item.children.map(shape).joined(separator: ","))]"
    }

    func testUpdateMatchesFullScanAndLeavesUnreportedFoldersAlone() throws {
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        let scanner = FolderScanner()
        let before = try scanner.scan(root)

        try Data(count: 500).write(to: root.appendingPathComponent("Busy/new.bin"))
        try files.removeItem(at: root.appendingPathComponent("Busy/b.bin"))
        try files.createDirectory(at: root.appendingPathComponent("Fresh/Deep"), withIntermediateDirectories: true)
        try Data(count: 7).write(to: root.appendingPathComponent("Fresh/Deep/c.bin"))
        try files.removeItem(at: root.appendingPathComponent("top.bin"))
        let changes = [
            ScanChange(path: root.appendingPathComponent("Busy").path + "/", recursive: false),
            ScanChange(path: root.appendingPathComponent("Fresh/Deep").path, recursive: true),
            ScanChange(path: root.appendingPathComponent("top.bin").path, recursive: true),
            ScanChange(path: "/somewhere/else", recursive: true)
        ]
        var visited = 0
        let updated = try scanner.update(before, changes: changes) { visited = $0 }
        XCTAssertEqual(shape(updated), shape(try scanner.scan(root)))
        XCTAssertEqual(updated.bytes, 607)
        XCTAssertLessThan(visited, 8)

        try Data(count: 900).write(to: root.appendingPathComponent("Keep/Inner/a.bin"))
        let untouched = try scanner.update(updated, changes: [ScanChange(path: root.appendingPathComponent("Busy").path, recursive: false)])
        XCTAssertEqual(untouched.bytes, 607)
        let caught = try scanner.update(untouched, changes: [ScanChange(path: root.deletingLastPathComponent().path, recursive: true)])
        XCTAssertEqual(caught.bytes, 1_407)
    }

    func testUpdateHandlesReplacedKindsAndMissingRoot() throws {
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        let scanner = FolderScanner()
        let before = try scanner.scan(root)
        try files.removeItem(at: root.appendingPathComponent("Keep"))
        try Data(count: 3).write(to: root.appendingPathComponent("Keep"))
        let updated = try scanner.update(before, changes: [ScanChange(path: root.path, recursive: false)])
        XCTAssertEqual(shape(updated), shape(try scanner.scan(root)))
        try files.removeItem(at: root)
        XCTAssertThrowsError(try scanner.update(updated, changes: [ScanChange(path: root.path, recursive: true)]))
    }

    func testTreeSnapshotRoundTripsAndRejectsDamage() throws {
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        try files.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("Keep"))
        let tree = try FolderScanner().scan(root)
        let data = try tree.snapshot()
        let restored = try ScanItem(snapshot: data)
        XCTAssertEqual(shape(restored), shape(tree))
        XCTAssertEqual(restored.children.map { PathScope.canonical($0.url.path) }, tree.children.map { PathScope.canonical($0.url.path) })
        XCTAssertEqual(restored.children.map(\.kind), tree.children.map(\.kind))
        XCTAssertThrowsError(try ScanItem(snapshot: data.dropLast(3)))
        XCTAssertThrowsError(try ScanItem(snapshot: data + Data([0])))
    }

    func testRestoredSearchIndexFindsFilesButCannotMoveThem() throws {
        let root = try fixture()
        defer { try? files.removeItem(at: root) }
        var index = MacIndex(root: root, home: root)
        try index.scan { _, _ in }
        let restored = try MacIndex(snapshot: try index.snapshot())
        XCTAssertEqual(restored.count, index.count)
        XCTAssertEqual(restored.scope.path, root.path)
        let live = try index.matches(.search("a.bin"), limit: 5)
        let saved = try restored.matches(.search("a.bin"), limit: 5)
        XCTAssertEqual(saved.items.map(\.url.path), live.items.map(\.url.path))
        XCTAssertEqual(saved.items.map(\.bytes), [100])
        var moved = false
        XCTAssertNoThrow(try index.move(live.items[0]) { _ in moved = true })
        XCTAssertTrue(moved)
        XCTAssertThrowsError(try restored.move(saved.items[0]) { _ in XCTFail("A restored index moved a file") })
    }

    func testStoreRoundTripsAndDiscardsUnreadableFiles() throws {
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)
        let header = SnapshotHeader(scope: "/tmp/scope", scannedAt: Date(timeIntervalSince1970: 1_000), eventID: 42, volume: "volume")
        let payload = Data((0..<10_000).map { UInt8($0 % 7) })
        try store.save(payload, header: header, as: "explorer")
        let loaded = try XCTUnwrap(store.load("explorer"))
        XCTAssertEqual(loaded.header, header)
        XCTAssertEqual(loaded.payload, payload)
        let file = directory.appendingPathComponent("explorer.snapshot")
        XCTAssertEqual(try files.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        try Data([9, 9, 9, 9, 9, 9]).write(to: file)
        XCTAssertNil(store.load("explorer"))
        XCTAssertFalse(files.fileExists(atPath: file.path))

        var old = header
        old.version = SnapshotStore.version + 1
        try store.save(payload, header: old, as: "explorer")
        XCTAssertNil(store.load("explorer"))
        XCTAssertNil(store.load("missing"))
    }

    func testPathScopeTreatsVolumeAliasesAsTheSamePlace() {
        XCTAssertTrue(PathScope.contains("/System/Volumes/Data", "/Users/someone/file"))
        XCTAssertTrue(PathScope.contains("/Users/someone", "/System/Volumes/Data/Users/someone/Library/"))
        XCTAssertEqual(PathScope.components(of: "/var/folders/x", under: "/private/var"), ["folders", "x"])
        XCTAssertFalse(PathScope.contains("/Users/some", "/Users/someone"))
        XCTAssertTrue(PathScope.overlaps("/Users/someone/Library/Caches", "/Users/someone"))
        XCTAssertFalse(PathScope.overlaps("/Users/someone/Library", "/Users/someone/Downloads/x"))
    }
}
