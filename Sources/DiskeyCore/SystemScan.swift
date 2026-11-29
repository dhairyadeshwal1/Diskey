import Foundation

public enum StorageApplication: Hashable, Sendable {
    case xcode, vscode, brave, chrome, spotify, simulator

    public var name: String {
        switch self {
        case .xcode: return "Xcode"
        case .vscode: return "VS Code"
        case .brave: return "Brave"
        case .chrome: return "Google Chrome"
        case .spotify: return "Spotify"
        case .simulator: return "Simulator"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .xcode: return "com.apple.dt.Xcode"
        case .vscode: return "com.microsoft.VSCode"
        case .brave: return "com.brave.Browser"
        case .chrome: return "com.google.Chrome"
        case .spotify: return "com.spotify.client"
        case .simulator: return "com.apple.iphonesimulator"
        }
    }
}

struct CleanupRule: Sendable {
    var name: String? = nil
    let explanation: String
    var quitApplication: StorageApplication? = nil
}

public struct CleanupCandidate: Identifiable, Sendable {
    public var id: URL { item.url }
    public var name: String { rule.name ?? item.name }
    public var explanation: String { rule.explanation }
    public var quitApplication: StorageApplication? { rule.quitApplication }
    public var canMoveToTrash: Bool { storageRemoval != .simulatorSharedCache }
    public let item: ScanItem
    fileprivate let rule: CleanupRule
    fileprivate let identity: FileIdentity
    fileprivate var storageRemoval: StorageRemoval? = nil
}

fileprivate enum StorageRemoval: Equatable, Sendable {
    case standard, simulatorSharedCache
}

public struct StorageDetail: Identifiable, Sendable {
    public var id: URL { item.url }
    public let name: String
    public let item: ScanItem
    public let action: String
    public let removal: CleanupCandidate?
}

fileprivate struct FileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let created: Date
    let changed: Date

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        self.init(attributes)
    }

    init?(_ attributes: [FileAttributeKey: Any]) {
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date,
              let changed = attributes[.modificationDate] as? Date else { return nil }
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.created = created
        self.changed = changed
    }

    func matchesDirectory(_ other: Self) -> Bool {
        device == other.device && inode == other.inode && created == other.created
    }
}

public struct SystemReport: Sendable {
    public var candidates: [CleanupCandidate] = []
    public var storageDetails: [StorageDetail] = []
    public var findings: [ScanItem] = []
    public var notes: [String] = []

    public mutating func removeItems(at paths: Set<String>) {
        guard !paths.isEmpty else { return }
        func wasRemoved(_ url: URL) -> Bool {
            paths.contains(url.path) || paths.contains { url.path.hasPrefix($0 + "/") }
        }
        candidates.removeAll { wasRemoved($0.id) }
        storageDetails.removeAll { wasRemoved($0.id) }
        findings.removeAll { wasRemoved($0.id) }
    }

    public var cleanupBytes: Int64 {
        candidates.reduce(0) { sum, candidate in
            let (value, overflow) = sum.addingReportingOverflow(candidate.item.bytes)
            return overflow ? .max : value
        }
    }
}

public struct SystemScan: Sendable {
    private let home: URL
    private let sharedLibrary: URL
    private let systemVolumes: URL?

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        sharedLibrary = URL(fileURLWithPath: "/Library")
        systemVolumes = URL(fileURLWithPath: "/System/Volumes")
    }

    init(home: URL, sharedLibrary: URL, systemVolumes: URL? = nil) {
        self.home = home.resolvingSymlinksInPath()
        self.sharedLibrary = sharedLibrary.resolvingSymlinksInPath()
        self.systemVolumes = systemVolumes?.resolvingSymlinksInPath()
    }

    private var rules: [String: CleanupRule] {
        var paths = [
            "Library/Caches/Homebrew/downloads": "Homebrew stores downloaded installers and archives here. Finish active installations first. Future installs may download them again.",
            "Library/Caches/CocoaPods": "CocoaPods stores downloaded dependencies here. Finish any active pod installs first. Future installs may need to download them again.",
            "Library/Caches/org.swift.swiftpm/repositories": "Swift Package Manager stores copies of dependency repositories here. Finish active builds and package updates first. The next resolution may fetch them again.",
            ".npm/_cacache": "npm stores package downloads here. Finish active installs first. Future installs may need an internet connection.",
            "Library/Caches/pip/http-v2": "Pip stores downloaded HTTP responses here. Finish active installs first. Future installs may need to download packages again.",
            "Library/Caches/pip/wheels": "Pip stores built Python packages here. Finish active installs first. Future installs may need to rebuild or download packages.",
            ".cache/pip/http-v2": "Pip stores downloaded HTTP responses here. Finish active installs first. Future installs may need to download packages again.",
            ".cache/pip/wheels": "Pip stores built Python packages here. Finish active installs first. Future installs may need to rebuild or download packages."
        ].mapValues { CleanupRule(explanation: $0) }
        paths["Library/Developer/Xcode/DerivedData"] = CleanupRule(
            name: "Xcode DerivedData", explanation: "Finish active builds and quit Xcode first. The next build may take longer.",
            quitApplication: .xcode)
        paths["Library/Application Support/Code/CachedExtensionVSIXs"] = CleanupRule(
            name: "VS Code extension installers", explanation: "Downloaded copies of extension installers. Quit VS Code first. Reinstalling or downgrading may require downloading the installer again.",
            quitApplication: .vscode)
        paths["Library/Application Support/Code/Cache"] = CleanupRule(
            name: "VS Code web cache", explanation: "Web resources cached by VS Code. Quit VS Code first. The editor may fetch these resources again.",
            quitApplication: .vscode)
        paths["Library/Application Support/Code/CachedData"] = CleanupRule(
            name: "VS Code JavaScript cache", explanation: "Generated JavaScript cache. Quit VS Code first. The editor rebuilds this cache when needed.",
            quitApplication: .vscode)
        for profile in ["Browser", "Default"] {
            let root = "Library/Caches/com.spotify.client/\(profile)"
            paths[root + "/Cache/Cache_Data"] = CleanupRule(name: "Spotify web cache · \(profile)",
                explanation: "Temporary web resources used by Spotify. Spotify can fetch them again.", quitApplication: .spotify)
            paths[root + "/Code Cache"] = CleanupRule(name: "Spotify JavaScript cache · \(profile)",
                explanation: "Generated web code Spotify recreates as needed.", quitApplication: .spotify)
        }
        for (browser, directory) in [(StorageApplication.chrome, "Google/Chrome"), (.brave, "BraveSoftware/Brave-Browser")] {
            let relative = "Library/Caches/" + directory
            let base = home.appendingPathComponent(relative)
            guard (try? directPath(base, below: home)) == true,
                  let profiles = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { continue }
            for profile in profiles where profile == "Default" || profile.range(of: #"^Profile [0-9]+$"#, options: .regularExpression) != nil {
                paths[relative + "/" + profile + "/Cache/Cache_Data"] = CleanupRule(
                    name: "\(browser.name) web cache · \(profile)",
                    explanation: "Quit \(browser.name) first. Pages may need to download again.", quitApplication: browser)
            }
        }
        return paths
    }

    var cleanupPaths: [String: CleanupRule] {
        Dictionary(uniqueKeysWithValues: rules.map { (home.appendingPathComponent($0.key).path, $0.value) })
    }

    func candidate(_ item: ScanItem, rule: CleanupRule, device: dev_t, inode: ino_t) -> CleanupCandidate? {
        guard let identity = FileIdentity(item.url), identity.inode == inode,
              identity.device == UInt64(UInt32(bitPattern: device)) else { return nil }
        return CleanupCandidate(item: item, rule: rule, identity: identity)
    }

    // Check each component so a link in an ancestor cannot redirect a known location.
    private func directPath(_ url: URL, below base: URL) throws -> Bool {
        var current = url
        while current.path != base.path {
            guard current.path.hasPrefix(base.path + "/") else { return false }
            let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink != false { return false }
            current.deleteLastPathComponent()
        }
        return true
    }

    public func discover(onlyCleanup: Bool = false, includeOtherStorage: Bool = true,
                         progress: (String, Int) -> Void) throws -> SystemReport {
        var report = SystemReport()
        var count = 0
        var roots: [(base: URL, url: URL)] = []
        if !onlyCleanup && includeOtherStorage {
            let locations = ["Library/Caches", "Library/Logs", "Library/Application Support",
                             "Library/Developer", "Library/Containers", "Library/Group Containers"]
            roots = locations.map { (home, home.appendingPathComponent($0)) }
            roots += ["Caches", "Logs", "Application Support", "Developer"].map {
                (sharedLibrary, sharedLibrary.appendingPathComponent($0))
            }
        }
        let known = cleanupPaths
        roots += known.keys.sorted().map { (home, URL(fileURLWithPath: $0, isDirectory: true)) }
        for (base, root) in roots {
            try Task.checkCancellation()
            progress(root.path, count)
            do {
                guard try directPath(root, below: base) else {
                    report.notes.append("Skipped a symbolic link at \(root.path)")
                    continue
                }
            } catch {
                if (error as NSError).domain == NSCocoaErrorDomain &&
                    (error as NSError).code == NSFileReadNoSuchFileError { continue }
                report.notes.append("Couldn’t inspect \(root.path). \(error.localizedDescription)")
                continue
            }

            let rule = known[root.path]
            let identity = rule == nil ? nil : FileIdentity(root)
            let previousCount = count
            let item = try FolderScanner().scan(root, retainingLevels: rule == nil ? 1 : 0) { scanned in
                count = previousCount + scanned
                progress(root.path, count)
            }
            if item.isIncomplete {
                report.notes.append("\(root.path) — \(item.issue ?? "Some contents couldn’t be measured.")")
            }
            if let rule {
                if !item.isIncomplete, item.bytes > 0, let identity, FileIdentity(root) == identity {
                    report.candidates.append(CleanupCandidate(item: item, rule: rule, identity: identity))
                }
            } else {
                report.findings += item.children.filter { $0.bytes > 0 || $0.isIncomplete }
            }
        }
        if !onlyCleanup {
            report.storageDetails = try measureStorageDetails { path, checked in
                progress(path, count + checked)
            }
        }
        report.candidates.sort { $0.item.bytes > $1.item.bytes }
        report.findings.sort { $0.bytes > $1.bytes }
        return report
    }

    private struct StorageLocation {
        let base: URL
        let path: String
        let name: String
        let action: String
        var quitApplication: StorageApplication? = nil
        var removal: StorageRemoval? = .standard

        var url: URL { base.appendingPathComponent(path) }
    }

    private var storageLocations: [StorageLocation] {
        var locations = [
            StorageLocation(base: sharedLibrary, path: "Developer/CoreSimulator/Caches/dyld", name: "Simulator shared cache",
                action: "Shut down running simulated devices first. CoreSimulator may rebuild the cache.",
                quitApplication: .simulator, removal: .simulatorSharedCache),
            StorageLocation(base: home, path: "Library/Developer/CoreSimulator/Devices", name: "Simulator devices",
                action: "Removes simulated devices, their installed apps, and their data. Shut down running devices first.",
                quitApplication: .simulator),
            StorageLocation(base: home, path: "Library/Developer/Xcode/Archives", name: "Xcode archives",
                action: "Removes archived builds and their debugging symbols.", quitApplication: .xcode),
            StorageLocation(base: home, path: "Library/Caches/com.microsoft.VSCode.ShipIt", name: "VS Code updater files",
                action: "A pending update may need to be downloaded again.", quitApplication: .vscode),
            StorageLocation(base: home, path: "Library/Caches/com.brave.Browser/org.sparkle-project.Sparkle", name: "Brave updater files",
                action: "A pending update may need to be downloaded again.", quitApplication: .brave),
            StorageLocation(base: home, path: "Library/Caches/com.spotify.client", name: "Spotify cache directory",
                action: "Includes Spotify’s web cache and managed media. Offline content may need to be downloaded again.",
                quitApplication: .spotify),
            StorageLocation(base: home, path: "Library/Caches/com.openai.codex", name: "Codex app cache directory",
                action: "Finish active Codex tasks and quit Codex before deleting its cache."),
            StorageLocation(base: home, path: ".cache/codex-runtimes", name: "Codex runtime downloads",
                action: "Finish active Codex tasks first. Codex may need to download the runtimes again."),
            StorageLocation(base: home, path: "Library/Application Support/minecraft", name: "Minecraft data",
                action: "Close Minecraft and its launcher first. This removes local worlds, mods, and settings."),
            StorageLocation(base: home, path: "Library/Application Support/MobileSync/Backup", name: "iPhone and iPad backups",
                action: "Removes local device backups. Finish any backup or restore first.")
        ]
        if let systemVolumes {
            locations.append(StorageLocation(base: systemVolumes, path: "VM", name: "macOS virtual memory",
                action: "macOS manages the active swap files in this location.", removal: nil))
        }
        return locations
    }

    private func measureStorageDetails(progress: (String, Int) -> Void) throws -> [StorageDetail] {
        var details: [StorageDetail] = []
        var checked = 0
        for location in storageLocations {
            try Task.checkCancellation()
            let url = location.url
            let sharedCache = location.removal == .simulatorSharedCache
            let item: ScanItem
            var candidate: CleanupCandidate?
            do {
                guard try directPath(url, below: location.base) else { continue }
                let identity = location.removal == nil ? nil : FileIdentity(url)
                progress(url.path, checked)
                let previous = checked
                item = try FolderScanner().scan(url, retainingLevels: sharedCache ? .max : 0, allocatedSize: true,
                                                sameVolumeOnly: location.removal != nil) { count in
                    checked = previous + count
                    progress(url.path, checked)
                }
                if let removal = location.removal, let identity, !item.isIncomplete,
                   item.kind == .folder, (try? directPath(url, below: location.base)) == true, FileIdentity(url) == identity {
                    let rule = CleanupRule(name: location.name, explanation: location.action,
                                           quitApplication: location.quitApplication)
                    candidate = CleanupCandidate(item: item, rule: rule, identity: identity, storageRemoval: removal)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch {
                item = ScanItem(url: url, kind: .folder, bytes: 0, isIncomplete: true,
                                issue: error.localizedDescription, children: [])
            }
            if item.isIncomplete || (sharedCache ? containsSimulatorCache(item) : item.bytes > 0) {
                details.append(StorageDetail(name: location.name, item: item, action: location.action, removal: candidate))
            }
        }
        return details.sorted { $0.item.bytes > $1.item.bytes }
    }

    public func moveToTrash(_ candidate: CleanupCandidate, afterQuittingApp: Bool = false) throws {
        guard candidate.canMoveToTrash else { throw CleanupError.simulatorRequiresPermanentDeletion }
        try move(candidate, afterQuittingApp: afterQuittingApp) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    public func deletePermanently(_ candidate: CleanupCandidate, afterQuittingApp: Bool = false) throws {
        try move(candidate, sameVolumeOnly: true, afterQuittingApp: afterQuittingApp) { url in
            if candidate.storageRemoval == .simulatorSharedCache {
                try deleteSharedSimulatorCache(url, identity: candidate.identity)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    func move(_ candidate: CleanupCandidate, sameVolumeOnly: Bool = false, afterQuittingApp: Bool = false,
              using trash: (URL) throws -> Void) throws {
        let url = URL(fileURLWithPath: candidate.item.url.path)
        let base: URL
        if let removal = candidate.storageRemoval {
            guard let location = storageLocations.first(where: { $0.url.path == url.path && $0.removal == removal }) else {
                throw CleanupError.changed
            }
            base = location.base
        } else {
            guard cleanupPaths[url.path] != nil else { throw CleanupError.changed }
            base = home
        }
        let refresh = afterQuittingApp && candidate.quitApplication != nil && candidate.canMoveToTrash
        guard try directPath(url, below: base),
              let identity = FileIdentity(url),
              refresh ? candidate.identity.matchesDirectory(identity) : candidate.identity == identity else {
            throw CleanupError.changed
        }
        let current = try FolderScanner().scan(url, retainingLevels: 0, allocatedSize: candidate.storageRemoval != nil,
                                               sameVolumeOnly: sameVolumeOnly || candidate.storageRemoval != nil)
        guard !current.isIncomplete, current.kind == .folder, refresh || current.bytes == candidate.item.bytes,
              try directPath(url, below: base), FileIdentity(url) == identity else {
            throw CleanupError.changed
        }
        try trash(url)
        if candidate.storageRemoval == .simulatorSharedCache {
            try verifySharedSimulatorCacheRemoval(url)
            return
        }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let remaining = FileIdentity(attributes), identity.matchesDirectory(remaining) {
                throw CleanupError.stillPresent
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
    }

    private func containsSimulatorCache(_ item: ScanItem) -> Bool {
        (item.kind == .file && item.name.hasPrefix("dyld_sim_shared_cache_")) ||
            item.children.contains(where: containsSimulatorCache)
    }

    private func deleteSharedSimulatorCache(_ url: URL, identity: FileIdentity) throws {
        guard url.path == "/Library/Developer/CoreSimulator/Caches/dyld", FileIdentity(url) == identity else {
            throw CleanupError.changed
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "runtime", "dyld_shared_cache", "remove", "--all"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CleanupError.simulatorFailed(message) }
    }

    private func verifySharedSimulatorCacheRemoval(_ url: URL) throws {
        // CoreSimulator can keep the directory even after removing its caches.
        do {
            guard try directPath(url, below: sharedLibrary) else { throw CleanupError.changed }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        let remaining = try FolderScanner().scan(url, allocatedSize: true, sameVolumeOnly: true)
        guard !remaining.isIncomplete, !containsSimulatorCache(remaining) else { throw CleanupError.simulatorCacheRemaining }
    }

    private enum CleanupError: LocalizedError {
        case changed
        case stillPresent
        case simulatorRequiresPermanentDeletion
        case simulatorCacheRemaining
        case simulatorFailed(String)

        var errorDescription: String? {
            switch self {
            case .changed: "This folder changed or could not be verified. Scan again to review it."
            case .stillPresent: "The reviewed folder is still at its original location. Removal could not be confirmed."
            case .simulatorRequiresPermanentDeletion: "Use Delete Permanently to remove the shared Simulator cache."
            case .simulatorCacheRemaining: "Diskey couldn’t verify that all shared Simulator cache files were removed."
            case .simulatorFailed(let message):
                message.isEmpty ? "Xcode’s Simulator service couldn’t remove the shared cache." : message
            }
        }
    }
}
