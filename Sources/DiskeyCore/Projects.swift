import Darwin
import Foundation

public struct EngineProjectArtifact: Decodable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let project: String
    public let kind: String
    public let measurement: EngineMeasurement
    public let identity: EngineFileIdentity
    public let activity: String

    public var title: String {
        switch kind {
        case "node_dependencies": return "Node packages"
        case "rust_build": return "Rust build"
        case "swift_build": return "Swift build"
        case "python_environment": return "Python environment"
        case "next_build": return "Next.js build"
        case "cocoapods": return "CocoaPods"
        default: return "Build folder"
        }
    }

    public var rebuild: String {
        switch kind {
        case "node_dependencies": return "Run npm install in the project to get it back."
        case "python_environment": return "Create the environment again and reinstall its packages to get it back."
        case "cocoapods": return "Run pod install in the project to get it back."
        default: return "The next build recreates it, and that build takes longer."
        }
    }
}

/// Moves reviewed build folders to Trash after checking each is still the folder the scan measured.
public enum ProjectRemoval {
    public struct Outcome: Sendable {
        public let moved: [EngineProjectArtifact]
        public let failures: [(path: String, reason: String)]
    }

    static let manifests: [String: [String]] = [
        "node_modules": ["package.json"], "target": ["Cargo.toml"], ".venv": ["pyproject.toml"], ".build": ["Package.swift"],
        ".next": ["package.json"], "Pods": ["Podfile"], "venv": ["pyproject.toml", "requirements.txt", "setup.py"],
    ]

    public static func trash(_ selected: Set<String>, in artifacts: [EngineProjectArtifact],
                             using move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Outcome {
        var moved: [EngineProjectArtifact] = []
        var failures: [(String, String)] = []
        for artifact in artifacts where selected.contains(artifact.path) {
            if let reason = refusal(artifact) { failures.append((artifact.path, reason)); continue }
            do {
                try move(URL(fileURLWithPath: artifact.path))
                moved.append(artifact)
            } catch {
                failures.append((artifact.path, error.localizedDescription))
            }
        }
        return Outcome(moved: moved, failures: failures)
    }

    /// Nil when `artifact` is still the same real folder beside its project file and no Git operation is running.
    public static func refusal(_ artifact: EngineProjectArtifact) -> String? {
        let url = URL(fileURLWithPath: artifact.path)
        let project = url.deletingLastPathComponent()
        var info = stat()
        guard lstat(artifact.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              UInt64(bitPattern: Int64(info.st_dev)) == artifact.identity.device, UInt64(info.st_ino) == artifact.identity.inode,
              let resolved = realpath(artifact.path, nil) else { return "Changed since the scan. Scan again first." }
        defer { free(resolved) }
        guard String(cString: resolved) == artifact.path, project.path == artifact.project else { return "Changed since the scan. Scan again first." }
        guard let names = manifests[url.lastPathComponent], names.contains(where: { name in
            var file = stat()
            return lstat(project.appendingPathComponent(name).path, &file) == 0 && file.st_mode & S_IFMT == S_IFREG
        }) else { return "Its project file is gone, so Diskey can’t confirm this is a build folder." }
        if [".git/index.lock", ".git/shallow.lock", ".git/HEAD.lock"].contains(where: { FileManager.default.fileExists(atPath: project.appendingPathComponent($0).path) }) {
            return "Git is working in this project. Try again when it finishes."
        }
        return nil
    }
}
