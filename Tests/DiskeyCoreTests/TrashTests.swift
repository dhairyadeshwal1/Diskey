import Foundation
import XCTest
@testable import DiskeyCore

final class TrashTests: XCTestCase {
    func testDeletesOnlyReviewedItemAndLeavesLinkTargetIntact() throws {
        try withTrash { trash, directory in
            let target = directory.deletingLastPathComponent().appendingPathComponent("Keep outside Trash")
            let other = directory.appendingPathComponent("Keep in Trash")
            let link = directory.appendingPathComponent("Link")
            try Data().write(to: target)
            try Data().write(to: other)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            let item = try XCTUnwrap(trash.items().first { $0.url.path == link.path })
            try trash.delete(item)

            XCTAssertEqual(try trash.items().map(\.url.lastPathComponent), [other.lastPathComponent])
            XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testRejectsReplacementAtReviewedPath() throws {
        try withTrash { trash, directory in
            let files = FileManager.default
            let original = directory.appendingPathComponent("Cache")
            let restored = directory.deletingLastPathComponent().appendingPathComponent("Restored cache")
            try files.createDirectory(at: original, withIntermediateDirectories: false)
            let item = try XCTUnwrap(trash.items().first)
            try files.moveItem(at: original, to: restored)
            try files.createDirectory(at: original, withIntermediateDirectories: false)

            XCTAssertThrowsError(try trash.delete(item))
            XCTAssertTrue(files.fileExists(atPath: original.path))
            XCTAssertTrue(files.fileExists(atPath: restored.path))

            try trash.delete(XCTUnwrap(trash.items().first))
            XCTAssertTrue(try trash.items().isEmpty)
        }
    }

    private func withTrash(_ test: (Trash, URL) throws -> Void) throws {
        let files = FileManager.default
        let sandbox = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = sandbox.appendingPathComponent("Trash", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: sandbox) }
        try test(Trash(directory: directory), directory)
    }
}
