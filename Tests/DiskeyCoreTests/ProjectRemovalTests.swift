import XCTest
@testable import DiskeyCore

final class ProjectRemovalTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diskey-projects-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(base.path, nil).map { String(cString: $0) }))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func project(_ name: String, manifest: String?, folder: String) throws -> EngineProjectArtifact {
        let project = root.appendingPathComponent(name)
        let build = project.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: build.appendingPathComponent("file"))
        if let manifest { try Data("{}".utf8).write(to: project.appendingPathComponent(manifest)) }
        return try artifact(path: build.path, project: project.path)
    }

    private func artifact(path: String, project: String, inode: UInt64? = nil) throws -> EngineProjectArtifact {
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        let json = """
        {"path": "\(path)", "project": "\(project)", "kind": "node_dependencies", "activity": "unknown",
         "measurement": {"logical_bytes": 1, "allocated_bytes": 4096, "complete": true},
         "identity": {"device": \(UInt64(bitPattern: Int64(info.st_dev))), "inode": \(inode ?? UInt64(info.st_ino)),
                      "modified_seconds": 0, "modified_nanoseconds": 0, "changed_seconds": 0, "changed_nanoseconds": 0}}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(EngineProjectArtifact.self, from: Data(json.utf8))
    }

    func testMovesOnlySelectedFoldersThatStillMatchTheScan() throws {
        let web = try project("web", manifest: "package.json", folder: "node_modules")
        let other = try project("other", manifest: "package.json", folder: "node_modules")
        var moved: [String] = []
        let outcome = ProjectRemoval.trash([web.path], in: [web, other]) { moved.append($0.path) }
        XCTAssertEqual(moved, [web.path])
        XCTAssertEqual(outcome.moved.map(\.path), [web.path])
        XCTAssertTrue(outcome.failures.isEmpty)
    }

    func testRefusesFoldersWithoutAProjectFileOrWithAnUnknownName() throws {
        let orphan = try project("orphan", manifest: nil, folder: "node_modules")
        let source = try project("code", manifest: "package.json", folder: "src")
        let wrong = try project("mixed", manifest: "Cargo.toml", folder: "node_modules")
        let outcome = ProjectRemoval.trash([orphan.path, source.path, wrong.path], in: [orphan, source, wrong]) { _ in XCTFail("nothing may move") }
        XCTAssertTrue(outcome.moved.isEmpty)
        XCTAssertEqual(outcome.failures.count, 3)
    }

    func testRefusesReplacedFoldersLinksAndBusyRepositories() throws {
        let web = try project("web", manifest: "package.json", folder: "node_modules")
        let replaced = try artifact(path: web.path, project: web.project, inode: web.identity.inode &+ 1)
        XCTAssertNotNil(ProjectRemoval.refusal(replaced))

        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: linked.appendingPathComponent("package.json"))
        let link = linked.appendingPathComponent("node_modules")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: web.path))
        XCTAssertNotNil(ProjectRemoval.refusal(try artifact(path: link.path, project: linked.path)))

        XCTAssertNil(ProjectRemoval.refusal(web))
        let git = URL(fileURLWithPath: web.project).appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data().write(to: git.appendingPathComponent("index.lock"))
        XCTAssertNotNil(ProjectRemoval.refusal(web))
    }
}
