import Foundation

public struct EngineCandidate: Codable, Identifiable {
    public var id: String { path }
    public let path: String
    public let kind: String
    public let explanation: String
    public let consequences: String
    public let activity: String
    public let risk: String
    public let measurement: EngineMeasurement
    public var canQuarantine: Bool { kind == "recognized_cache" && risk == "rebuildable" && measurement.complete && activity == "idle" }
}

public struct EngineMeasurement: Codable, Sendable {
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64
    public let complete: Bool
    public var newestModifiedUnixSeconds: Int64?
}

public struct EngineIssue: Codable, Sendable { public let path: String; public let detail: String; public let kind: String? }
public struct EngineInventory: Codable { public let readable: Bool }
public struct EngineReport: Codable {
    public let inventory: EngineInventory?
    public let candidates: [EngineCandidate]
    public let issues: [EngineIssue]
    public let omittedIssueCount: UInt64
    public let budgetExhausted: Bool
    public let cancelled: Bool
    public let sizingNote: String
}

public struct EngineStorageItem: Codable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let description: String
    public let measurement: EngineMeasurement
}

public struct EngineStorageGroup: Codable, Identifiable {
    public let id: String
    public let allocatedBytes: UInt64
    public let complete: Bool
}

public struct EngineStorageReport: Codable {
    public let schemaVersion: Int
    public let readOnly: Bool
    public let caches: [EngineCandidate]
    public let storageDetails: [EngineStorageItem]
    public let findings: [EngineStorageItem]
    /// Absent in reports saved before the breakdown existed.
    public let breakdown: [EngineStorageGroup]?
    public let issues: [EngineIssue]
    public let omittedIssueCount: UInt64
    public let visitedEntries: UInt64
    public let cancelled: Bool
    public let budgetExhausted: Bool
    public let sizingNote: String
}

public struct EngineRecoveryItem: Decodable, Identifiable {
    public let id: String
    public let original: String
    public let stored: String
    public let state: String
    public let detail: String
    public var canRestore: Bool { ["quarantined", "trashed", "recovery_required", "restoring"].contains(state) }
}

public struct EngineReceipt: Decodable { public let items: [EngineRecoveryItem]; public let interrupted: Bool }
public struct EngineProgress: Decodable {
    public let phase: String
    public let visitedEntries: UInt64
    public let contentBytes: UInt64?
    public init(phase: String, visitedEntries: UInt64, contentBytes: UInt64? = nil) {
        self.phase = phase; self.visitedEntries = visitedEntries; self.contentBytes = contentBytes
    }
}
public struct EngineResponse: Decodable {
    public let event: String
    public let message: String?
    public let report: EngineReport?
    public let candidates: [EngineCandidate]?
    public let receipt: EngineReceipt?
    public let items: [EngineRecoveryItem]?
    public let item: EngineRecoveryItem?
    public let progress: EngineProgress?
    public let storage: EngineStorageReport?
    public let exploration: EngineExplorationReport?
    public let applications: EngineApplicationList?
    public let uninstallReport: EngineUninstallReport?
    public let uninstallCandidates: [EngineUninstallCandidate]?
    public let uninstallReceipt: EngineUninstallReceipt?
    public let uninstallRecords: [EngineUninstallRecord]?
    public let uninstallRecord: EngineUninstallRecord?
    public let leftoverReport: EngineLeftoverReport?
    public let large: EngineLargeReport?
}

public enum EngineCommand {
    case inspectApp(String), uninstall, prepare([Int]), quarantine, cancelPlan, recovery, restore(String), trash(String), rescan
    case leftovers, prepareLeftovers([String]), removeLeftovers

    fileprivate var object: [String: Any] {
        switch self {
        case .inspectApp(let path): return ["op": "inspect", "path": path]
        case .uninstall: return ["op": "uninstall"]
        case .prepare(let indices): return ["op": "prepare", "indices": indices]
        case .quarantine: return ["op": "quarantine"]
        case .cancelPlan: return ["op": "cancel_plan"]
        case .recovery: return ["op": "recovery"]
        case .restore(let id): return ["op": "restore", "id": id]
        case .trash(let id): return ["op": "trash", "id": id]
        case .rescan: return ["op": "rescan"]
        case .leftovers: return ["op": "leftovers"]
        case .prepareLeftovers(let paths): return ["op": "prepare_leftovers", "paths": paths]
        case .removeLeftovers: return ["op": "remove_leftovers"]
        }
    }
}

public final class EngineClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DiskeyEngine.session", qos: .userInitiated)
    private let lock = NSLock()
    private let engine: URL
    private let native: URL
    private let home: URL
    private let roots: [URL]
    private var process: Process?
    private var stopped = false
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffered = Data()
    private var endedMessage = "Engine session ended. Any interrupted moves can be checked in Recovery after restarting."
    private let onProgress: @Sendable (EngineProgress) -> Void

    public init(engine: URL, native: URL, home: URL, applicationRoots: [URL], onProgress: @escaping @Sendable (EngineProgress) -> Void = { _ in }) {
        self.engine = engine; self.native = native; self.home = home; roots = applicationRoots
        self.onProgress = onProgress
    }

    public func startUninstaller() async throws -> EngineResponse {
        try await start(arguments: ["uninstall", "--home", home.path, "--native-bridge", native.path] + roots.flatMap { ["--apps", $0.path] }, requiresNative: true)
    }

    public func start() async throws -> EngineResponse {
        try await start(arguments: ["serve", "--home", home.path, "--native-bridge", native.path, "--remember-ownership"] + roots.flatMap { ["--apps", $0.path] }, requiresNative: true)
    }

    public func inspectStorage(sharedLibrary: URL? = nil, virtualMemory: URL? = nil, systemLocations: Bool = false, includeOtherStorage: Bool = false) async throws -> EngineStorageReport {
        var arguments = ["storage", "--home", home.path]
        if let sharedLibrary { arguments += ["--shared-library", sharedLibrary.path] }
        if let virtualMemory { arguments += ["--virtual-memory", virtualMemory.path] }
        if systemLocations {
            arguments += ["--system-root", "/", "--user-temp", NSTemporaryDirectory()]
            let cache = URL(fileURLWithPath: NSTemporaryDirectory()).deletingLastPathComponent().appendingPathComponent("C")
            if cache.path.hasPrefix("/var/folders/") || cache.path.hasPrefix("/private/var/folders/") { arguments += ["--user-cache", cache.path] }
        }
        if includeOtherStorage { arguments.append("--include-other-storage") }
        let request = arguments
        return try await withTaskCancellationHandler {
            let response = try await start(arguments: request, requiresNative: false)
            guard response.event == "storage", let report = response.storage, report.schemaVersion == 1, report.readOnly else { throw failure("The engine returned an invalid storage inspection report.") }
            return report
        } onCancel: { self.stop() }
    }

    /// Read-only search for build folders that sit beside a project file. Exclusions are relative to `root`.
    public func findProjects(root: URL, exclusions: [String]) async throws -> EngineExplorationReport {
        let request = ["projects", "--root", root.path] + exclusions.flatMap { ["--exclude", $0] }
        return try await withTaskCancellationHandler {
            let response = try await start(arguments: request, requiresNative: false, endedMessage: "The search ended before a report was returned. Try scanning again.")
            guard response.event == "projects", let report = response.exploration, report.schemaVersion == 1, report.readOnly, report.projectArtifacts != nil else { throw failure("The engine returned an invalid project report.") }
            return report
        } onCancel: { self.stop() }
    }

    /// Read-only search for installers, AI models, backups, simulators and virtual machines.
    public func findLargeItems(applicationRoots: [URL]) async throws -> EngineLargeReport {
        let request = ["large", "--home", home.path] + applicationRoots.flatMap { ["--apps", $0.path] }
        return try await withTaskCancellationHandler {
            let response = try await start(arguments: request, requiresNative: false, endedMessage: "The search ended before a report was returned. Try scanning again.")
            guard response.event == "large", let report = response.large, report.schemaVersion == 1, report.readOnly else { throw failure("The engine returned an invalid large-item report.") }
            return report
        } onCancel: { self.stop() }
    }

    /// Read-only, content-verified duplicate search below `root`. Exclusions are relative to `root`.
    public func findDuplicates(root: URL, exclusions: [String], minimumBytes: UInt64, includeHidden: Bool) async throws -> EngineExplorationReport {
        var arguments = ["duplicates", "--root", root.path, "--min-bytes", String(minimumBytes)]
        arguments += exclusions.flatMap { ["--exclude", $0] }
        if includeHidden { arguments.append("--include-hidden") }
        let request = arguments
        return try await withTaskCancellationHandler {
            let response = try await start(arguments: request, requiresNative: false, endedMessage: "The duplicate search ended before a report was returned. Try scanning again.")
            guard response.event == "duplicates", let report = response.exploration, report.schemaVersion == 1, report.readOnly else { throw failure("The engine returned an invalid duplicate report.") }
            return report
        } onCancel: { self.stop() }
    }

    private func start(arguments: [String], requiresNative: Bool, endedMessage: String? = nil) async throws -> EngineResponse {
        try await perform {
            guard FileManager.default.isExecutableFile(atPath: self.engine.path), !requiresNative || FileManager.default.isExecutableFile(atPath: self.native.path) else {
                throw self.failure("The engine helpers are missing. Build and launch Diskey with run-diskey.sh.")
            }
            let process = Process()
            if let endedMessage { self.endedMessage = endedMessage }
            else if !requiresNative { self.endedMessage = "Storage inspection ended before a report was returned. Try scanning again." }
            let input = Pipe(), output = Pipe()
            process.executableURL = self.engine
            process.arguments = arguments
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.stopped, self.process == nil else { throw self.failure("Engine session was cancelled or already started.") }
            try process.run()
            self.process = process
            self.input = input.fileHandleForWriting
            self.output = output.fileHandleForReading
        }
        return try await perform { try self.readResponse() }
    }

    public func send(_ command: EngineCommand) async throws -> EngineResponse {
        try await perform {
            guard let input = self.input else { throw self.failure("Engine session is not running.") }
            var data = try JSONSerialization.data(withJSONObject: command.object)
            data.append(10)
            try input.write(contentsOf: data)
            return try self.readResponse()
        }
    }

    public func stop() {
        lock.lock()
        stopped = true
        if let process, process.isRunning { process.terminate() }
        lock.unlock()
    }

    deinit { stop() }

    private func readResponse() throws -> EngineResponse {
        guard let output else { throw failure("Engine output is unavailable.") }
        while true {
            if let newline = buffered.firstIndex(of: 10) {
                let line = buffered[..<newline]
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let result = try decoder.decode(EngineResponse.self, from: line)
                buffered.removeSubrange(...newline)
                if let progress = result.progress, result.event == "progress" { onProgress(progress); continue }
                if result.event == "error" { throw failure(result.message ?? "The engine could not complete this operation.") }
                return result
            }
            // Filling a fixed-size buffer would block the live request/response session.
            let data = output.availableData
            guard !data.isEmpty else { throw failure(endedMessage) }
            buffered.append(data)
            guard buffered.count <= 32 * 1024 * 1024 else { stop(); throw failure("Engine response exceeded the display limit. Try a smaller scan.") }
        }
    }

    private func perform<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func failure(_ message: String) -> NSError { NSError(domain: "DiskeyEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
