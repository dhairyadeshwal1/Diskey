import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class StorageReviewModel: RetainedScan<Bool, EngineStorageReport> {
    var scrollOffset: CGFloat = 0
    @Published var includeOtherStorage = false
    var report: EngineStorageReport? { value }

    init(coordinator: ScanCoordinator, scanOperation: Operation? = nil) {
        super.init(coordinator: coordinator, operation: scanOperation ?? { includeOtherStorage, progress in
            guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else {
                throw CocoaError(.fileNoSuchFile)
            }
            let client = EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: FileManager.default.homeDirectoryForCurrentUser, applicationRoots: []) { update in
                progress("Measuring · \(update.visitedEntries.formatted()) items checked")
            }
            defer { client.stop() }
            return try await client.inspectStorage(sharedLibrary: URL(fileURLWithPath: "/Library"), virtualMemory: URL(fileURLWithPath: "/System/Volumes/VM"), systemLocations: true, includeOtherStorage: includeOtherStorage)
        })
    }

    func isAffected(by paths: [String]) -> Bool {
        guard let report else { return scanning }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let measured = [home + "/Library", "/Library", "/System/Volumes/VM"]
            + report.caches.map(\.path) + report.storageDetails.map(\.path) + report.findings.map(\.path)
        return paths.contains { path in measured.contains { PathScope.overlaps($0, path) } }
    }

    @discardableResult
    func restore(_ report: EngineStorageReport, includeOtherStorage: Bool, scannedAt: Date) -> Bool {
        guard restore(scope: includeOtherStorage, value: report, scannedAt: scannedAt, stale: true, attempted: false) else { return false }
        self.includeOtherStorage = includeOtherStorage
        return true
    }
}

struct SystemReview: View {
    let openCleanup: () -> Void
    let openTrash: () -> Void
    let openLeftovers: () -> Void
    let openLargeItems: () -> Void
    let close: () -> Void
    @ObservedObject var model: StorageReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "System Data", subtitle: "See what fills System Data, and what you can clear.") {
                Button("Scan Again") { model.refresh(model.includeOtherStorage) }.disabled(model.scanning)
                Button("Review Cleanup", action: openCleanup)
            }
            Toggle("Scan other Library storage", isOn: $model.includeOtherStorage)
                .toggleStyle(.checkbox)
                .onChange(of: model.includeOtherStorage) { _ in model.scrollOffset = 0; model.refresh(model.includeOtherStorage) }
            if model.scanning { StatusRow(text: model.progress, cancel: model.cancel) }
            if let date = model.scannedAt {
                LastScanned(date: date, note: model.stale ? (model.scanning ? "Updating" : "Needs refresh") : nil)
            }
            if model.cancelled { Notice(text: "Inspection canceled. Previous results, if any, are retained.") }
            if let error = model.error, model.report != nil { Notice(text: error, symbol: "exclamationmark.triangle", tint: .orange) }
            if let report = model.report {
                if report.budgetExhausted || report.cancelled {
                    Notice(text: "This inspection is incomplete. The results show only the storage that was checked.", symbol: "exclamationmark.triangle", tint: .orange)
                }
                List {
                    if let groups = report.breakdown, !groups.isEmpty {
                        Section("Where the space goes · \(size(totalBytes(groups.map(\.allocatedBytes)) + purgeable)) found") {
                            ForEach(groups) { groupRow($0) }
                            if purgeable > 0 {
                                breakdownRow(symbol: "clock.arrow.circlepath", title: "Space macOS frees by itself", bytes: purgeable,
                                             detail: "Time Machine snapshots and other purgeable data. macOS clears it when something needs the room.", action: nil)
                            }
                        }
                    }
                    Section("Caches") {
                        if report.caches.isEmpty { Text("No caches found.") }
                        ForEach(report.caches) { candidate in
                            HStack(spacing: 12) {
                                FileIcon(url: URL(fileURLWithPath: candidate.path), size: 28)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.headline).fontWeight(.medium)
                                    if let more = candidate.remainder { Text(more).font(.callout).foregroundStyle(.secondary) }
                                    Text(abbreviatedPath(candidate.path)).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(candidate.path)
                                    if !candidate.measurement.complete { Text("Incomplete measurement").font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Text(size(candidate.measurement.logicalBytes)).monospacedDigit().foregroundStyle(.secondary)
                                RevealButton(url: URL(fileURLWithPath: candidate.path))
                            }.padding(.vertical, 4)
                        }
                    }
                    if !report.storageDetails.isEmpty {
                        Section("App and system storage") {
                            ForEach(report.storageDetails) { item in storageRow(item) }
                        }
                    }
                    if model.includeOtherStorage {
                        Section("Other Library storage, largest first") {
                            if report.findings.isEmpty { Text("No measured items in these locations.") }
                            ForEach(report.findings) { item in storageRow(item) }
                        }
                    }
                    if !report.issues.isEmpty || report.omittedIssueCount > 0 {
                        Section("Couldn’t be checked") {
                            ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                                Text("\(issue.path) — \(issue.detail)").font(.caption).textSelection(.enabled)
                            }
                            if report.omittedIssueCount > 0 { Text("\(report.omittedIssueCount) additional issues omitted.") }
                        }
                    }
                }
                .cardList()
                .background(RememberScroll(offset: Binding(get: { model.scrollOffset }, set: { model.scrollOffset = $0 })))
                Text("This screen only shows where space goes. To free it, use Review Cleanup.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let error = model.error {
                QuietState(symbol: "exclamationmark.triangle", title: "Inspection couldn’t finish", detail: error)
                Button("Try Again") { model.refresh(model.includeOtherStorage) }
            } else {
                QuietState(symbol: "internaldrive", title: model.scanning ? "Inspecting storage" : model.cancelled ? "Inspection canceled" : "Ready to inspect",
                    detail: model.scanning ? "Checking the requested locations. You can keep using Diskey while this runs." : "Scan again to inspect these locations.")
            }
        }
        .padding(28)
        .onAppear { model.ensure(model.includeOtherStorage) }
    }

    private func storageRow(_ item: EngineStorageItem) -> some View {
        HStack(spacing: 12) {
            FileIcon(url: URL(fileURLWithPath: item.path), size: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).fontWeight(.medium)
                Text(item.description).font(.callout).foregroundStyle(.secondary)
                Text(abbreviatedPath(item.path)).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer()
            Text("\(size(item.measurement.allocatedBytes))\(item.measurement.complete ? "" : " · Incomplete")").monospacedDigit().foregroundStyle(.secondary)
            RevealButton(url: URL(fileURLWithPath: item.path))
        }.padding(.vertical, 4)
    }

    /// Space macOS reports as reclaimable on demand: local snapshots and purgeable files.
    private var purgeable: UInt64 {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        guard let important = values?.volumeAvailableCapacityForImportantUsage, let free = values?.volumeAvailableCapacity, important > Int64(free) else { return 0 }
        return UInt64(important - Int64(free))
    }

    private func groupRow(_ group: EngineStorageGroup) -> some View {
        let row: (symbol: String, title: String, detail: String, action: (String, () -> Void)?) = {
            switch group.id {
            case "app_caches": return ("sparkles", "App caches", "Files apps saved to work faster and can make again.", ("Review Cleanup", openCleanup))
            case "app_data": return ("square.stack.3d.up", "App data", "Settings, databases and downloads your apps keep, including data from apps you already removed.", ("Find Leftovers", openLeftovers))
            case "developer": return ("hammer", "Developer files", "Xcode build data, simulators and device files.", ("Review Cleanup", openCleanup))
            case "device_backups": return ("iphone", "iPhone and iPad backups", "Backups stored on this Mac.", ("Open Large Items", openLargeItems))
            case "mail_messages": return ("envelope", "Mail and Messages", "Messages and attachments kept on this Mac. Manage them in Mail and Messages.", nil)
            case "logs": return ("doc.text", "Logs and diagnostics", "Records macOS and apps write. macOS trims its own.", nil)
            case "temporary": return ("hourglass", "Temporary files", "Working files apps left open. Restarting your Mac clears most of them.", nil)
            case "memory": return ("memorychip", "Memory files", "Disk space macOS borrows when memory is full. Restarting shrinks it.", nil)
            case "system_updates": return ("arrow.down.circle", "macOS updates", "Downloaded updates. Installing the update removes them.", nil)
            case "diskey_recovery": return ("arrow.uturn.backward.circle", "Diskey recovery", "Items you removed with Diskey and can still put back.", ("Review Cleanup", openCleanup))
            case "trash": return ("trash", "Trash", "Files waiting to be deleted for good.", ("Open Trash", openTrash))
            default: return ("internaldrive", "Other", "", nil)
            }
        }()
        return breakdownRow(symbol: row.symbol, title: row.title, bytes: group.allocatedBytes, detail: row.detail, action: row.action)
    }

    private func breakdownRow(symbol: String, title: String, bytes: UInt64, detail: String, action: (String, () -> Void)?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(size(bytes)).monospacedDigit().foregroundStyle(.secondary)
            if let action { Button(action.0, action: action.1).controlSize(.small) }
        }.padding(.vertical, 4)
    }

    private func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file) }
}
