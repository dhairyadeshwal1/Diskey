import Darwin
import Foundation

public struct EngineLargeItem: Decodable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let kind: String
    public let title: String
    public let measurement: EngineMeasurement
    public let identity: EngineFileIdentity
    public let removable: Bool

    public var kindTitle: String {
        switch kind {
        case "installer": return "Installer"
        case "unfinished_download": return "Unfinished download"
        case "ai_model": return "AI model"
        case "xcode_archive": return "Xcode archive"
        case "simulator": return "Simulator"
        case "device_backup": return "Device backup"
        case "virtual_machine": return "Virtual machine"
        default: return "Large item"
        }
    }

    /// What removing it costs, or where to remove it when Diskey shouldn't.
    public var advice: String {
        switch (kind, removable) {
        case ("installer", true): return "Download it again if you ever need to reinstall."
        case ("installer", false): return "Drag it from Applications to the Trash in Finder."
        case ("unfinished_download", _): return "A download that never finished. Start it again if you still want the file."
        case ("ai_model", _): return "Quit the app that uses it first. You can download the model again."
        case ("xcode_archive", _): return "Keep archives of builds you shipped: Xcode needs them to read their crash reports."
        case ("simulator", _): return "Remove simulators in Xcode → Settings → Components."
        case ("device_backup", _): return "Manage backups in Finder: select your device, then Manage Backups."
        case ("virtual_machine", _): return "Remove it from the app that created it, so that app’s list stays correct."
        default: return ""
        }
    }
}

public struct EngineLargeReport: Decodable, Sendable {
    public let schemaVersion: Int
    public let readOnly: Bool
    public let items: [EngineLargeItem]
    public let localSnapshots: [String]
    public let issues: [String]
    public let cancelled: Bool
}

/// Moves reviewed large items to Trash after checking each is still the item the scan measured.
public enum LargeItemRemoval {
    public struct Outcome: Sendable {
        public let moved: [EngineLargeItem]
        public let failures: [(path: String, reason: String)]
    }

    public static func trash(_ selected: Set<String>, in items: [EngineLargeItem], home: URL,
                             using move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Outcome {
        var moved: [EngineLargeItem] = []
        var failures: [(String, String)] = []
        for item in items where selected.contains(item.path) {
            if let reason = refusal(item, home: home) { failures.append((item.path, reason)); continue }
            do {
                try move(URL(fileURLWithPath: item.path))
                moved.append(item)
            } catch {
                failures.append((item.path, error.localizedDescription))
            }
        }
        return Outcome(moved: moved, failures: failures)
    }

    /// Nil when `item` is still the same real file or folder, at least two levels inside the home folder.
    public static func refusal(_ item: EngineLargeItem, home: URL) -> String? {
        guard item.removable else { return "Another app manages this item." }
        guard let real = realpath(home.path, nil) else { return "Outside the folders Diskey removes large items from." }
        let base = String(cString: real)
        free(real)
        guard item.path.hasPrefix(base + "/"), item.path.dropFirst(base.count + 1).split(separator: "/").count >= 2 else {
            return "Outside the folders Diskey removes large items from."
        }
        var info = stat()
        guard lstat(item.path, &info) == 0, [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT),
              UInt64(bitPattern: Int64(info.st_dev)) == item.identity.device, UInt64(info.st_ino) == item.identity.inode,
              let resolved = realpath(item.path, nil) else { return "Changed since the scan. Scan again first." }
        defer { free(resolved) }
        return String(cString: resolved) == item.path ? nil : "Changed since the scan. Scan again first."
    }
}
