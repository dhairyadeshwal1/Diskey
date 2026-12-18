import XCTest
import Darwin
@testable import DiskeyCore

final class SearchReviewTests: XCTestCase {
    private func canonicalTemporaryDirectory() -> URL {
        let path = realpath(FileManager.default.temporaryDirectory.path, nil)!
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    func testFreshReviewMeasuresAndRejectsChangedFile() throws {
        let root = canonicalTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.txt")
        try Data([1, 2, 3]).write(to: file)
        let reviewed = try MacIndex.review(file, home: root)
        XCTAssertEqual(reviewed.match.bytes, 3)
        var validated = false
        try reviewed.index.move(reviewed.match) { _ in validated = true }
        XCTAssertTrue(validated)
        try Data([1, 2, 3, 4]).write(to: file, options: .atomic)
        XCTAssertThrowsError(try reviewed.index.move(reviewed.match) { _ in XCTFail("Changed file moved") })
    }

    func testFreshReviewRejectsProtectedLocationsAndSymlinkAncestors() throws {
        let files = FileManager.default
        let root = canonicalTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let file = library.appendingPathComponent("private.txt")
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try MacIndex.review(file, home: root))
        let link = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: link, withDestinationURL: library)
        XCTAssertThrowsError(try MacIndex.review(link.appendingPathComponent("private.txt"), home: root))
        XCTAssertThrowsError(try MacIndex.review(URL(fileURLWithPath: "/"), home: root))
    }
}
