import AppKit
import DiskeyCore
import SwiftUI

struct DuplicateScope: Equatable {
    var minimumBytes: UInt64 = 1 << 20
    var includeHidden = false
}

@MainActor
final class DuplicatesModel: RetainedScan<DuplicateScope, EngineExplorationReport> {
    /// Top-level folders that belong to macOS. `.nofollow`, `.resolve`, and `.vol` alias the whole disk.
    nonisolated static let systemFolders = ["System", "Library", "private", "usr", "bin", "sbin", "dev", "cores", "Volumes",
                                "opt", "etc", "var", "tmp", "home", ".vol", ".nofollow", ".resolve", ".file"]

    @Published var settings = DuplicateScope()
    @Published var selected = Set<String>()
    @Published private(set) var removed = Set<String>()
    @Published private(set) var moving = false
    @Published var confirming = false
    @Published var notice: String?
    var didMutate: (([String]) -> Void)?
    private var mutationTask: Task<Void, Never>?

    init(coordinator: ScanCoordinator, scanOperation: Operation? = nil) {
        super.init(coordinator: coordinator, operation: scanOperation ?? { scope, progress in
            guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else { throw CocoaError(.fileNoSuchFile) }
            let client = EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: FileManager.default.homeDirectoryForCurrentUser, applicationRoots: []) { update in
                if update.phase == "comparing" {
                    progress("Comparing files · \(formattedBytes(update.contentBytes ?? 0)) read")
                } else {
                    progress("Looking for files · \(update.visitedEntries.formatted()) items checked")
                }
            }
            defer { client.stop() }
            return try await client.findDuplicates(root: URL(fileURLWithPath: "/"), exclusions: DuplicatesModel.exclusions(),
                                                   minimumBytes: scope.minimumBytes, includeHidden: scope.includeHidden)
        })
    }

    /// macOS folders plus every user's Library, where copies belong to apps and removing one breaks them.
    nonisolated static func exclusions() -> [String] {
        let users = (try? FileManager.default.contentsOfDirectory(atPath: "/Users")) ?? []
        return systemFolders + users.map { "Users/\($0)/Library" }
    }

    func scan() {
        selected = []
        removed = []
        notice = nil
        refresh(settings)
    }

    /// Groups as currently shown: copies already moved to Trash are dropped, singletons hidden.
    var groups: [EngineDuplicateGroup] {
        (value?.duplicates ?? []).compactMap { group in
            let files = group.files.filter { !removed.contains($0.path) }
            return files.count > 1 ? EngineDuplicateGroup(files: files, bytesPerFile: group.bytesPerFile) : nil
        }
    }

    var reclaimableBytes: UInt64 { totalBytes(groups.map { $0.bytesPerFile * UInt64($0.files.count - 1) }) }
    var selectedBytes: UInt64 { totalBytes(groups.flatMap(\.files).filter { selected.contains($0.path) }.map(\.logicalBytes)) }

    /// A copy can be selected only while another copy in its group stays unselected.
    func canToggle(_ file: EngineObservedFile, in group: EngineDuplicateGroup) -> Bool {
        guard !moving else { return false }
        return selected.contains(file.path) || group.files.filter { !selected.contains($0.path) }.count > 1
    }

    func toggle(_ file: EngineObservedFile, in group: EngineDuplicateGroup) {
        guard canToggle(file, in: group) else { return }
        if selected.contains(file.path) { selected.remove(file.path) } else { selected.insert(file.path) }
    }

    /// Selects every copy except the oldest in each group, which is usually the original.
    func selectExtraCopies() {
        guard !moving else { return }
        selected = []
        for group in groups {
            let keep = group.files.min { a, b in
                (a.identity.modifiedSeconds, a.identity.modifiedNanoseconds, a.path) < (b.identity.modifiedSeconds, b.identity.modifiedNanoseconds, b.path)
            }
            selected.formUnion(group.files.filter { $0.path != keep?.path }.map(\.path))
        }
    }

    func moveSelected() {
        guard !moving, !selected.isEmpty else { return }
        let request = selected, groups = groups
        moving = true
        notice = "Moving \(plural(request.count, "copy", "copies")) to Trash…"
        mutationTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { DuplicateRemoval.trash(request, in: groups) }.value
            guard let self else { return }
            let moved = outcome.moved.map(\.path)
            self.removed.formUnion(moved)
            self.selected.subtract(moved)
            self.moving = false
            let freed = formattedBytes(totalBytes(outcome.moved.map(\.logicalBytes)))
            if outcome.failures.isEmpty {
                self.notice = "Moved \(plural(moved.count, "copy", "copies")) to Trash (\(freed))."
            } else {
                let first = outcome.failures[0]
                self.notice = "Moved \(plural(moved.count, "copy", "copies")) to Trash. \(plural(outcome.failures.count, "copy", "copies")) stayed: \((first.path as NSString).lastPathComponent) — \(first.reason)"
            }
            if !moved.isEmpty { self.didMutate?(moved) }
        }
    }

    func shutdown() {
        cancel()
        mutationTask?.cancel()
    }
}

struct DuplicatesView: View {
    @ObservedObject var model: DuplicatesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "Duplicate Files", subtitle: "Find identical copies across your Mac and keep just one.") {
                Button(model.value == nil ? "Find Duplicates" : "Scan Again", action: model.scan)
                    .disabled(model.scanning || model.moving)
            }
            HStack(spacing: 18) {
                Picker("Minimum size", selection: $model.settings.minimumBytes) {
                    Text("1 MB").tag(UInt64(1) << 20)
                    Text("10 MB").tag(UInt64(10) << 20)
                    Text("100 MB").tag(UInt64(100) << 20)
                }.fixedSize()
                Toggle("Include hidden folders", isOn: $model.settings.includeHidden)
                    .toggleStyle(.checkbox)
                    .help("Hidden folders mostly hold app and developer tool files. Removing copies there can break those tools.")
            }.disabled(model.scanning)
            if model.scanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.progress).lineLimit(1).monospacedDigit()
                    Spacer()
                    Button("Cancel", action: model.cancel)
                }
            }
            if let date = model.scannedAt {
                LastScanned(date: date, note: model.stale ? "Needs refresh" : model.scope != model.settings ? "Scan again to apply new options" : nil)
            }
            if model.cancelled { Text("Search canceled. Previous results, if any, are retained.").font(.callout) }
            if let notice = model.notice { Text(notice).font(.callout).textSelection(.enabled) }
            if let report = model.value {
                results(report)
            } else if let error = model.error {
                QuietState(symbol: "exclamationmark.triangle", title: "The search couldn’t finish", detail: error)
            } else {
                QuietState(symbol: "doc.on.doc", title: model.scanning ? "Searching your Mac" : "Find duplicate files",
                           detail: model.scanning
                           ? "Diskey compares file contents, not just names. You can keep using Diskey while this runs."
                           : "Diskey searches every folder you can open on this Mac, except macOS system folders and app data in Library. Files in iCloud that aren’t downloaded are skipped.")
            }
        }
        .padding(28)
        .alert("Move \(plural(model.selected.count, "copy", "copies")) to Trash?", isPresented: $model.confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive, action: model.moveSelected)
        } message: {
            Text("At least one copy in each group is kept. Diskey checks that every file is unchanged since the scan before moving it. Items stay in Trash until you empty it.")
        }
    }

    /// Skipped links and special files are expected on every Mac and aren't worth listing.
    private func notable(_ report: EngineExplorationReport) -> [EngineIssue] {
        report.issues.filter { $0.kind != "symbolic_link" && $0.kind != "other_volume" && $0.detail != "Special file excluded" }
    }

    /// Warn only when the user's own files may be missing: other accounts are expected to be private.
    private func missedOwnFiles(_ report: EngineExplorationReport) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return report.cancelled || report.issues.contains { issue in
            issue.kind == "limit_reached" || (["unreadable", "changed_during_scan"].contains(issue.kind ?? "") && (issue.path == home || issue.path.hasPrefix(home + "/")))
        }
    }

    @ViewBuilder private func results(_ report: EngineExplorationReport) -> some View {
        let groups = model.groups
        let issues = notable(report)
        if missedOwnFiles(report) {
            Text("Some locations couldn’t be checked. Results include only the files Diskey could read.")
                .font(.callout).foregroundStyle(.orange)
        }
        if groups.isEmpty {
            QuietState(symbol: "checkmark.circle", title: "No duplicates found",
                       detail: "No identical files at or above the minimum size were found in the searched locations.")
        } else {
            HStack {
                Text("\(plural(groups.count, "group")) · up to \(formattedBytes(model.reclaimableBytes)) in extra copies")
                    .font(.headline).monospacedDigit()
                Spacer()
                Button("Select Extra Copies", action: model.selectExtraCopies).disabled(model.moving)
                    .help("Selects every copy except the oldest in each group.")
                Button("Clear Selection") { model.selected = [] }.disabled(model.selected.isEmpty || model.moving)
            }
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.files) { file in row(file, group: group) }
                    } header: {
                        Text("\(plural(group.files.count, "identical copy", "identical copies")) · \(formattedBytes(group.bytesPerFile)) each")
                    }
                }
                if report.omittedDuplicateGroups > 0 {
                    Text("\(report.omittedDuplicateGroups.formatted()) smaller groups not shown. Raise the minimum size to see fewer groups.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !issues.isEmpty || report.omittedIssueCount > 0 {
                    Section("Scan limits") {
                        ForEach(Array(issues.prefix(200).enumerated()), id: \.offset) { _, issue in
                            Text("\(abbreviatedPath(issue.path)) — \(issue.detail)").font(.caption).textSelection(.enabled)
                        }
                        let hidden = UInt64(max(0, issues.count - 200)) + report.omittedIssueCount
                        if hidden > 0 { Text("\(hidden.formatted()) additional issues omitted.").font(.caption) }
                    }
                }
            }
            HStack {
                Text("Sizes are file lengths. Copies that share storage (APFS clones) can free less space than shown.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.moving { ProgressView().controlSize(.small) }
                Button("Move \(model.selected.isEmpty ? "" : "\(model.selected.count) ")to Trash… \(model.selected.isEmpty ? "" : "(\(formattedBytes(model.selectedBytes)))")") {
                    model.confirming = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.selected.isEmpty || model.moving)
            }
        }
    }

    private func row(_ file: EngineObservedFile, group: EngineDuplicateGroup) -> some View {
        let url = URL(fileURLWithPath: file.path)
        let modified = Date(timeIntervalSince1970: TimeInterval(file.identity.modifiedSeconds))
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { model.selected.contains(file.path) }, set: { _ in model.toggle(file, in: group) }))
                .toggleStyle(.checkbox).labelsHidden()
                .disabled(!model.canToggle(file, in: group))
                .help(model.canToggle(file, in: group) ? "Select this copy to move to Trash" : "At least one copy is always kept")
                .accessibilityLabel("Select \(url.lastPathComponent)")
            FileIcon(url: url, size: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1)
                Text(abbreviatedPath(url.deletingLastPathComponent().path)).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(file.path).textSelection(.enabled)
            }
            Spacer()
            Text("Modified \(modified.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.secondary)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.bordered)
        }.padding(.vertical, 2)
    }
}
