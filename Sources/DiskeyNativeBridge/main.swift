import AppKit
import Foundation
import Security
import Darwin

struct Operation: Decodable { let operation: String? }
struct TrashRequest: Decodable {
    let home: String
    let path: String
    let device: UInt64
    let inode: UInt64
}

func trash(_ request: TrashRequest) throws -> Data {
    let home = URL(fileURLWithPath: request.home).standardizedFileURL
    let source = URL(fileURLWithPath: request.path).standardizedFileURL
    let recovery = home.appendingPathComponent("Library/Application Support/DiskeyEngine/Recovery", isDirectory: true)
    let uninstallRecovery = home.appendingPathComponent("Library/Application Support/DiskeyEngine/UninstallRecovery", isDirectory: true)
    let isUninstall = source.deletingLastPathComponent() == uninstallRecovery
    guard source.deletingLastPathComponent() == recovery || isUninstall,
          source.lastPathComponent.hasPrefix("diskey-"), source.pathExtension == "item",
          source.resolvingSymlinksInPath() == source else {
        throw CocoaError(.fileWriteInvalidFileName)
    }
    var attributes = stat()
    guard lstat(source.path, &attributes) == 0,
          (attributes.st_mode & S_IFMT == S_IFDIR || (isUninstall && attributes.st_mode & S_IFMT == S_IFREG)),
          UInt64(attributes.st_dev) == request.device,
          UInt64(attributes.st_ino) == request.inode else {
        throw CocoaError(.fileReadUnknown)
    }
    var destination: NSURL?
    try FileManager.default.trashItem(at: source, resultingItemURL: &destination)
    guard let destination else { throw CocoaError(.fileWriteUnknown) }
    return try JSONSerialization.data(withJSONObject: ["path": destination.path ?? ""])
}

struct Request: Decodable {
    let paths: [String]
    let identifiers: [String]
    let home: String
    let known_paths: [String]?
    let activity_only: Bool?
}

struct PathObservation: Encodable {
    let path: String
    let exists: Bool
    let absence_verified: Bool
    let volume_id: String?
}

struct Claim: Encodable {
    let path: String
    let bundleID: String?
    let teamID: String?
    let groups: [String]
    let source: String
    let volumeID: String?

    enum CodingKeys: String, CodingKey {
        case path, groups, source
        case bundleID = "bundle_id", teamID = "team_id", volumeID = "volume_id"
    }
}

struct Snapshot: Encodable {
    let schema_version = 1
    let observed_at: Int64
    var claims: [Claim] = []
    var running_bundle_ids: Set<String> = []
    var process_names: Set<String> = []
    var failures: [String] = []
    var signatures_complete = true
    var processes_complete = false
    var registration_checked: Set<String> = []
    var path_observations: [PathObservation] = []
}

func collect(_ request: Request) throws -> Snapshot {
    guard request.paths.count <= 20_000, request.identifiers.count <= 40_000, (request.known_paths?.count ?? 0) <= 20_000 else {
        throw NSError(domain: "DiskeyEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "Native request exceeds limits"])
    }
    var result = Snapshot(observed_at: Int64(Date().timeIntervalSince1970))
    var pending = request.paths.map { ($0, "installed_code") }
    for path in request.known_paths ?? [] {
        guard path.hasPrefix("/") else { continue }
        var attributes = stat()
        let exists = lstat(path, &attributes) == 0
        let absent = !exists && (errno == ENOENT || errno == ENOTDIR)
        var ancestor = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: ancestor.path) && ancestor.path != "/" { ancestor.deleteLastPathComponent() }
        let volume = try? ancestor.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        result.path_observations.append(PathObservation(path: path, exists: exists, absence_verified: absent, volume_id: volume))
        if exists { pending.append((path, "historical_application")) }
    }
    for app in NSWorkspace.shared.runningApplications {
        if let id = app.bundleIdentifier { result.running_bundle_ids.insert(id.lowercased()) }
        if let url = app.bundleURL { pending.append((url.path, "running_application")) }
        if let executable = app.executableURL { result.process_names.insert(executable.lastPathComponent.lowercased()); result.process_names.insert(executable.path.lowercased()) }
    }
    if request.activity_only == true {
        result.signatures_complete = false
        try collectProcesses(&result)
        return result
    }
    for identifier in request.identifiers {
        guard identifier.count <= 255, identifier.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0) }) else { continue }
        for url in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier) {
            if FileManager.default.fileExists(atPath: url.path) { pending.append((url.path, "registered_application")) }
        }
        result.registration_checked.insert(identifier.lowercased())
    }
    for directory in ["/Library/LaunchAgents", "/Library/LaunchDaemons", request.home + "/Library/LaunchAgents"] {
        guard FileManager.default.fileExists(atPath: directory) else { continue }
        do {
            for url in try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: directory), includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey]) where url.pathExtension == "plist" {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
                guard values.isSymbolicLink != true, (values.fileSize ?? Int.max) <= 1_048_576 else { continue }
                let data = try Data(contentsOf: url)
                guard let job = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
                let executable = job["Program"] as? String ?? (job["ProgramArguments"] as? [String])?.first
                if let executable, executable.hasPrefix("/"), FileManager.default.fileExists(atPath: executable) {
                    pending.append((executable, "launch_job"))
                    if let label = job["Label"] as? String {
                        result.claims.append(Claim(path: executable, bundleID: label, teamID: nil, groups: [], source: "launch_job", volumeID: nil))
                    }
                }
            }
        } catch { result.failures.append("Could not inspect launch jobs in \(directory)") }
    }
    var seen = Set<String>()
    for (path, source) in pending {
        guard seen.insert(path).inserted, FileManager.default.fileExists(atPath: path) else { continue }
        let url = URL(fileURLWithPath: path)
        var identifier = Bundle(url: url)?.bundleIdentifier
        var team: String?
        var groups: [String] = []
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        if created == errSecSuccess, let code {
            var info: CFDictionary?
            let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
            if status == errSecSuccess, let values = info as? [String: Any] {
                identifier = identifier ?? values[kSecCodeInfoIdentifier as String] as? String
                team = values[kSecCodeInfoTeamIdentifier as String] as? String
                let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
                groups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []
            } else if status != errSecCSUnsigned {
                result.signatures_complete = false
                result.failures.append("Could not inspect signature: \(path)")
            }
        } else if created != errSecCSUnsigned {
            result.signatures_complete = false
            result.failures.append("Could not inspect code: \(path)")
        }
        let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        result.claims.append(Claim(path: path, bundleID: identifier, teamID: team, groups: groups, source: source, volumeID: volume))
    }
    try collectProcesses(&result)
    return result
}

func collectProcesses(_ result: inout Snapshot) throws {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-axo", "comm="]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus == 0, bytes.count <= 8_388_608, let text = String(data: bytes, encoding: .utf8) {
        for line in text.split(separator: "\n") {
            let command = line.trimmingCharacters(in: .whitespaces)
            result.process_names.insert(URL(fileURLWithPath: command).lastPathComponent.lowercased())
            if command.hasPrefix("/") { result.process_names.insert(command.lowercased()) }
        }
        result.processes_complete = true
    } else { result.failures.append("Process inventory unavailable") }
}

do {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard input.count <= 8_388_608 else { throw CocoaError(.fileReadTooLarge) }
    if try JSONDecoder().decode(Operation.self, from: input).operation == "trash" {
        FileHandle.standardOutput.write(try trash(JSONDecoder().decode(TrashRequest.self, from: input)))
    } else {
        let request = try JSONDecoder().decode(Request.self, from: input)
        let result = try collect(request)
        FileHandle.standardOutput.write(try JSONEncoder().encode(result))
    }
} catch {
    FileHandle.standardError.write(Data("DiskeyNativeBridge: \(error.localizedDescription)\n".utf8))
    exit(1)
}
