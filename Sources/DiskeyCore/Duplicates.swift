import Darwin
import Foundation

public struct EngineFileIdentity: Decodable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let modifiedSeconds: Int64
    public let modifiedNanoseconds: Int64
    public let changedSeconds: Int64
    public let changedNanoseconds: Int64
}

public struct EngineObservedFile: Decodable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64
    public let identity: EngineFileIdentity
}

public struct EngineDuplicateGroup: Decodable, Identifiable, Sendable {
    public var id: String { files.first?.path ?? "" }
    public let files: [EngineObservedFile]
    public let bytesPerFile: UInt64

    public init(files: [EngineObservedFile], bytesPerFile: UInt64) {
        self.files = files; self.bytesPerFile = bytesPerFile
    }
}

public struct EngineExplorationReport: Decodable, Sendable {
    public let schemaVersion: Int
    public let readOnly: Bool
    public let root: String
    public let duplicates: [EngineDuplicateGroup]
    public let omittedDuplicateGroups: UInt64
    public let projectArtifacts: [EngineProjectArtifact]?
    public let issues: [EngineIssue]
    public let omittedIssueCount: UInt64
    public let visitedEntries: UInt64
    public let contentBytesRead: UInt64
    public let cancelled: Bool
    public let incomplete: Bool
}

/// Moves reviewed duplicate copies to Trash while guaranteeing one verified copy remains.
public enum DuplicateRemoval {
    public struct Outcome: Sendable {
        public let moved: [EngineObservedFile]
        public let failures: [(path: String, reason: String)]
    }

    struct Refused: LocalizedError {
        let errorDescription: String?
    }

    /// `selected` are paths to move. Each group must keep at least one unselected copy that still
    /// matches the scan; otherwise nothing in that group is moved.
    public static func trash(_ selected: Set<String>, in groups: [EngineDuplicateGroup],
                             using move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Outcome {
        var moved: [EngineObservedFile] = []
        var failures: [(String, String)] = []
        for group in groups {
            let chosen = group.files.filter { selected.contains($0.path) }
            guard !chosen.isEmpty else { continue }
            let kept = group.files.filter { !selected.contains($0.path) }
            guard kept.contains(where: unchanged) else {
                let reason = kept.isEmpty ? "Keep at least one copy." : "The copy you’re keeping changed or moved. Scan again first."
                failures += chosen.map { ($0.path, reason) }
                continue
            }
            for file in chosen {
                guard unchanged(file) else { failures.append((file.path, "Changed since the scan. Scan again first.")); continue }
                do {
                    try move(URL(fileURLWithPath: file.path))
                    moved.append(file)
                } catch {
                    failures.append((file.path, error.localizedDescription))
                }
            }
        }
        return Outcome(moved: moved, failures: failures)
    }

    /// True when `file` is still the regular file the engine compared, reached without symbolic links.
    public static func unchanged(_ file: EngineObservedFile) -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        guard let resolved = realpath(file.path, nil) else { return false }
        defer { free(resolved) }
        guard String(cString: resolved) == file.path else { return false }
        let identity = file.identity
        return UInt64(bitPattern: Int64(info.st_dev)) == identity.device
            && UInt64(info.st_ino) == identity.inode
            && UInt64(max(0, info.st_size)) == file.logicalBytes
            && Int64(info.st_mtimespec.tv_sec) == identity.modifiedSeconds
            && Int64(info.st_mtimespec.tv_nsec) == identity.modifiedNanoseconds
            && Int64(info.st_ctimespec.tv_sec) == identity.changedSeconds
            && Int64(info.st_ctimespec.tv_nsec) == identity.changedNanoseconds
    }
}
