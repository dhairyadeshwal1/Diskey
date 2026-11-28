import DiskeyCore
import Foundation
import XCTest

final class FolderScannerTests: XCTestCase {
    private let files = FileManager.default

    func testNestedSizesOrderingAndScanBoundary() throws {
        let workspace = try temporaryDirectory()
        defer { try? files.removeItem(at: workspace) }

        let chosen = try makeDirectory("Chosen", in: workspace)
        let outside = try makeDirectory("Outside", in: workspace)
        let nested = try makeDirectory("Nested", in: chosen)
        let deeper = try makeDirectory("Deeper", in: nested)
        _ = try makeDirectory("Empty", in: chosen)
        let outsideFile = try write("outside.bin", bytes: 16_384, in: outside)
        _ = try write("large.bin", bytes: 4_096, in: chosen)
        _ = try write(".small.bin", bytes: 128, in: chosen)
        _ = try write("medium.bin", bytes: 1_024, in: nested)
        _ = try write("tiny.bin", bytes: 256, in: deeper)

        let link = chosen.appendingPathComponent("Outside Link")
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        try files.createSymbolicLink(at: chosen.appendingPathComponent("Outside File"),
                                     withDestinationURL: outsideFile)
        try files.createSymbolicLink(at: deeper.appendingPathComponent("Loop"),
                                     withDestinationURL: chosen)

        var scannedCount = 0
        let scanner = FolderScanner()
        let result = try scanner.scan(chosen) { scannedCount = $0 }
        XCTAssertEqual(result.bytes, 5_504)
        XCTAssertFalse(result.isIncomplete)
        XCTAssertEqual(scannedCount, 11)
        XCTAssertEqual(result.children.map(\.name),
                       ["large.bin", "Nested", ".small.bin", "Empty", "Outside File", "Outside Link"])
        XCTAssertEqual(result.children.map(\.bytes), [4_096, 1_280, 128, 0, 0, 0])

        let scannedNested = try XCTUnwrap(result.children.first { $0.name == "Nested" })
        XCTAssertEqual(scannedNested.children.map(\.name), ["medium.bin", "Deeper"])
        let scannedDeeper = try XCTUnwrap(scannedNested.children.last)
        XCTAssertEqual(scannedDeeper.bytes, 256)
        XCTAssertEqual(scannedDeeper.children.map(\.name), ["tiny.bin", "Loop"])

        let empty = try XCTUnwrap(result.children.first { $0.name == "Empty" })
        XCTAssertTrue(empty.children.isEmpty)
        XCTAssertFalse(empty.isIncomplete)
        let outsideLinks = result.children.filter { $0.kind == .symbolicLink }
        XCTAssertEqual(outsideLinks.count, 2)
        XCTAssertTrue(outsideLinks.allSatisfy { $0.children.isEmpty })
        XCTAssertEqual(scannedDeeper.children.last?.kind, .symbolicLink)

        let linkResult = try scanner.scan(link)
        XCTAssertEqual(linkResult.kind, .symbolicLink)
        XCTAssertTrue(linkResult.children.isEmpty)
    }

    func testUnreadableFolderMarksAncestorTotalsIncomplete() throws {
        let workspace = try temporaryDirectory()
        defer { try? files.removeItem(at: workspace) }
        let nested = try makeDirectory("Nested", in: workspace)
        let denied = try makeDirectory("Denied", in: nested)
        _ = try write("hidden-by-permissions.bin", bytes: 1_024, in: denied)
        _ = try write("readable.bin", bytes: 64, in: nested)
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }

        let result = try FolderScanner().scan(workspace)
        let parent = try XCTUnwrap(result.children.first)
        let child = try XCTUnwrap(parent.children.first { $0.name == "Denied" })
        XCTAssertEqual(result.bytes, 64)
        XCTAssertEqual(parent.bytes, 64)
        XCTAssertTrue(result.isIncomplete)
        XCTAssertTrue(parent.isIncomplete)
        XCTAssertTrue(child.isIncomplete)
        XCTAssertEqual(child.issue, "macOS didn’t give Diskey permission to read this item.")
    }

    func testCanceledScanThrowsBeforeReading() async throws {
        let workspace = try temporaryDirectory()
        defer { try? files.removeItem(at: workspace) }

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FolderScanner().scan(workspace)
        }
        do {
            _ = try await task.value
            XCTFail("Expected a cancellation error")
        } catch is CancellationError {
            // Expected.
        }
    }

    private func temporaryDirectory() throws -> URL {
        try makeDirectory("DiskeyTests-\(UUID().uuidString)", in: files.temporaryDirectory)
    }

    private func makeDirectory(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func write(_ name: String, bytes: Int, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 42, count: bytes).write(to: url)
        return url
    }
}
