import Darwin
import Foundation
import XCTest
@testable import DiskeyCore

/// Builds an observed file the way the engine reports it.
func observedFile(_ url: URL) throws -> EngineObservedFile {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
    let json: [String: Any] = [
        "path": url.path, "logical_bytes": info.st_size, "allocated_bytes": Int(info.st_blocks) * 512,
        "identity": ["device": UInt64(bitPattern: Int64(info.st_dev)), "inode": info.st_ino,
                     "modified_seconds": info.st_mtimespec.tv_sec, "modified_nanoseconds": info.st_mtimespec.tv_nsec,
                     "changed_seconds": info.st_ctimespec.tv_sec, "changed_nanoseconds": info.st_ctimespec.tv_nsec]
    ]
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(EngineObservedFile.self, from: JSONSerialization.data(withJSONObject: json))
}

final class DuplicateRemovalTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let resolved = try XCTUnwrap(realpath(temporary.path, nil))
        directory = URL(fileURLWithPath: String(cString: resolved))
        free(resolved)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func group(_ names: [String]) throws -> EngineDuplicateGroup {
        let files = try names.map { name -> EngineObservedFile in
            let url = directory.appendingPathComponent(name)
            try Data("same".utf8).write(to: url)
            return try observedFile(url)
        }
        return EngineDuplicateGroup(files: files, bytesPerFile: 4)
    }

    func testMovesSelectedCopiesAndKeepsTheRest() throws {
        let group = try group(["a", "b", "c"])
        var moved: [String] = []
        let outcome = DuplicateRemoval.trash([group.files[1].path, group.files[2].path], in: [group]) { moved.append($0.path) }
        XCTAssertEqual(moved, [group.files[1].path, group.files[2].path])
        XCTAssertEqual(outcome.moved.count, 2)
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    func testRefusesToMoveEveryCopy() throws {
        let group = try group(["a", "b"])
        var moved: [String] = []
        let outcome = DuplicateRemoval.trash(Set(group.files.map(\.path)), in: [group]) { moved.append($0.path) }
        XCTAssertTrue(moved.isEmpty)
        XCTAssertEqual(outcome.failures.count, 2)
    }

    func testRefusesWhenTheKeptCopyIsGoneOrChanged() throws {
        let group = try group(["a", "b"])
        try FileManager.default.removeItem(atPath: group.files[0].path)
        var moved: [String] = []
        let outcome = DuplicateRemoval.trash([group.files[1].path], in: [group]) { moved.append($0.path) }
        XCTAssertTrue(moved.isEmpty, "Moving the only remaining copy would lose the data")
        XCTAssertEqual(outcome.failures.count, 1)
    }

    func testRefusesACopyThatChangedSinceTheScan() throws {
        let group = try group(["a", "b"])
        try Data("edited".utf8).write(to: URL(fileURLWithPath: group.files[1].path))
        var moved: [String] = []
        let outcome = DuplicateRemoval.trash([group.files[1].path], in: [group]) { moved.append($0.path) }
        XCTAssertTrue(moved.isEmpty)
        XCTAssertEqual(outcome.failures.count, 1)
    }

    func testRefusesAPathReachedThroughASymbolicLink() throws {
        let group = try group(["a", "b"])
        let linked = directory.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: directory)
        let original = group.files[1]
        let viaLink = try observedFile(linked.appendingPathComponent("b"))
        XCTAssertTrue(DuplicateRemoval.unchanged(original))
        XCTAssertFalse(DuplicateRemoval.unchanged(viaLink))
    }
}

/// Runs the real engine so the Rust and Swift identity formats can't silently drift apart.
final class DuplicateEngineContractTests: XCTestCase {
    func testEngineReportDecodesAndItsIdentitiesVerify() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let engine = ["target/debug/diskey-engine", "target/release/diskey-engine"].map({ repository.appendingPathComponent($0) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("Build the engine with `cargo build` first.")
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        for name in ["one", "two"] { try Data(repeating: 9, count: 4096).write(to: temporary.appendingPathComponent(name)) }

        let process = Process()
        let output = Pipe()
        process.executableURL = engine
        process.arguments = ["duplicates", "--root", temporary.path, "--min-bytes", "1024"]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let line = try XCTUnwrap(data.split(separator: 10).last)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(EngineResponse.self, from: line)
        XCTAssertEqual(response.event, "duplicates")
        let group = try XCTUnwrap(response.exploration?.duplicates.first)
        XCTAssertEqual(group.files.count, 2)
        for file in group.files { XCTAssertTrue(DuplicateRemoval.unchanged(file), "Engine identity must verify in Swift: \(file.path)") }
        var moved: [String] = []
        let outcome = DuplicateRemoval.trash([group.files[1].path], in: [group]) { moved.append($0.path) }
        XCTAssertEqual(moved, [group.files[1].path])
        XCTAssertTrue(outcome.failures.isEmpty)
    }
}
