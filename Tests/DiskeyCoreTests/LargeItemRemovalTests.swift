import XCTest
@testable import DiskeyCore

final class LargeItemRemovalTests: XCTestCase {
    private func item(_ url: URL, removable: Bool = true) throws -> EngineLargeItem {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        let json = """
        {"path":\(String(data: try JSONEncoder().encode(url.path), encoding: .utf8)!),"kind":"installer","title":"x","removable":\(removable),
         "measurement":{"logical_bytes":1,"allocated_bytes":1,"unique_files":1,"hard_link_aliases":0,"complete":true},
         "identity":{"device":\(UInt64(bitPattern: Int64(info.st_dev))),"inode":\(info.st_ino),"modified_seconds":0,"modified_nanoseconds":0,"changed_seconds":0,"changed_nanoseconds":0}}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(EngineLargeItem.self, from: Data(json.utf8))
    }

    func testMovesOnlyUnchangedRemovableItemsInsideHome() throws {
        let temporary = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)!))
        let home = temporary.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let downloads = home.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let installer = downloads.appendingPathComponent("Old.dmg"), managed = downloads.appendingPathComponent("Managed.dmg")
        let replaced = downloads.appendingPathComponent("Replaced.dmg"), top = home.appendingPathComponent("Top.dmg")
        for url in [installer, managed, replaced, top] { try Data("x".utf8).write(to: url) }
        var items = [try item(installer), try item(managed, removable: false), try item(replaced), try item(top)]
        try FileManager.default.removeItem(at: replaced)
        try Data("new".utf8).write(to: downloads.appendingPathComponent("Other.dmg"))
        try FileManager.default.moveItem(at: downloads.appendingPathComponent("Other.dmg"), to: replaced)
        let outside = temporary.appendingPathComponent(UUID().uuidString + ".dmg")
        try Data("x".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        items.append(try item(outside))

        var moved: [String] = []
        let outcome = LargeItemRemoval.trash(Set(items.map(\.path)), in: items, home: home) { moved.append($0.path) }
        XCTAssertEqual(moved, [installer.path])
        XCTAssertEqual(outcome.moved.map(\.path), [installer.path])
        XCTAssertEqual(outcome.failures.count, 4)
    }
}
