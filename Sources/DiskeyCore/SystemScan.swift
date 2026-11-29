import Foundation

public struct CleanupCandidate: Identifiable, Sendable {
    public var id: URL { item.url }
    public let item: ScanItem
    public let explanation: String
    fileprivate let identity: FileIdentity
}

fileprivate struct FileIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let changed: Date

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let changed = attributes[.modificationDate] as? Date else { return nil }
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.changed = changed
    }
}

public struct SystemReport: Sendable {
    public var candidates: [CleanupCandidate] = []
    public var findings: [ScanItem] = []
    public var notes: [String] = []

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

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        sharedLibrary = URL(fileURLWithPath: "/Library")
    }

    init(home: URL, sharedLibrary: URL) {
        self.home = home.resolvingSymlinksInPath()
        self.sharedLibrary = sharedLibrary
    }

    private var rules: [String: String] {
        var paths = [
            "Library/Developer/Xcode/DerivedData": "Xcode stores build products and indexes here. Finish active builds and quit Xcode first. The next build may take longer.",
            "Library/Caches/Homebrew/downloads": "Homebrew stores downloaded installers and archives here. Finish active installations first. Future installs may download them again.",
            ".npm/_cacache": "npm stores package downloads here. Finish active installs first. Future installs may need an internet connection.",
            "Library/Caches/pip/http-v2": "Pip stores downloaded HTTP responses here. Finish active installs first. Future installs may need to download packages again.",
            "Library/Caches/pip/wheels": "Pip stores built Python packages here. Finish active installs first. Future installs may need to rebuild or download packages."
        ]
        for (browser, directory) in [("Chrome", "Google/Chrome"), ("Brave", "BraveSoftware/Brave-Browser")] {
            let relative = "Library/Caches/" + directory
            let base = home.appendingPathComponent(relative)
            guard (try? directPath(base, below: home)) == true,
                  let profiles = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { continue }
            for profile in profiles where profile == "Default" || profile.range(of: #"^Profile [0-9]+$"#, options: .regularExpression) != nil {
                paths[relative + "/" + profile + "/Cache/Cache_Data"] = "\(browser) stores web resources here for \(profile). Quit \(browser) first. Pages may need to download again."
            }
        }
        return paths
    }

    var cleanupPaths: [String: String] {
        Dictionary(uniqueKeysWithValues: rules.map { (home.appendingPathComponent($0.key).path, $0.value) })
    }

    func candidate(_ item: ScanItem, explanation: String, device: dev_t, inode: ino_t) -> CleanupCandidate? {
        guard let identity = FileIdentity(item.url), identity.inode == inode,
              identity.device == UInt64(UInt32(bitPattern: device)) else { return nil }
        return CleanupCandidate(item: item, explanation: explanation, identity: identity)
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

    public func discover(onlyCleanup: Bool = false, progress: (String, Int) -> Void) throws -> SystemReport {
        var report = SystemReport()
        var count = 0
        // Keep only immediate entries in memory. The scanner still measures every descendant.
        let locations = ["Library/Caches", "Library/Logs", "Library/Application Support",
                         "Library/Developer", "Library/Containers", "Library/Group Containers"]
        var roots = locations.map { (home, home.appendingPathComponent($0)) }
        roots += ["Caches", "Logs", "Application Support", "Developer"].map {
            (sharedLibrary, sharedLibrary.appendingPathComponent($0))
        }
        // Measure the exact cleanup locations as well. Their sizes are included in the broader findings.
        if onlyCleanup { roots.removeAll() }
        let known = rules
        roots += known.keys.sorted().map { (home, home.appendingPathComponent($0)) }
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

            let rule = known.first { home.appendingPathComponent($0.key).path == root.path }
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
                    report.candidates.append(CleanupCandidate(item: item, explanation: rule.value, identity: identity))
                }
            } else {
                report.findings += item.children.filter { $0.bytes > 0 || $0.isIncomplete }
            }
        }
        report.candidates.sort { $0.item.bytes > $1.item.bytes }
        report.findings.sort { $0.bytes > $1.bytes }
        return report
    }

    public func moveToTrash(_ candidate: CleanupCandidate) throws {
        try move(candidate) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func move(_ candidate: CleanupCandidate, using trash: (URL) throws -> Void) throws {
        let url = URL(fileURLWithPath: candidate.item.url.path)
        guard rules.keys.contains(where: { home.appendingPathComponent($0).path == url.path }),
              try directPath(url, below: home), FileIdentity(url) == candidate.identity else {
            throw CleanupError.changed
        }
        let current = try FolderScanner().scan(url, retainingLevels: 0)
        guard !current.isIncomplete, current.kind == .folder, current.bytes == candidate.item.bytes,
              try directPath(url, below: home), FileIdentity(url) == candidate.identity else {
            throw CleanupError.changed
        }
        try trash(url)
    }

    private enum CleanupError: LocalizedError {
        case changed
        var errorDescription: String? { "This folder changed or could not be verified. Scan again to review it." }
    }
}
