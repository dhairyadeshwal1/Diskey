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
                progress("\(update.phase.replacingOccurrences(of: "_", with: " ").capitalized) · \(update.visitedEntries.formatted()) entries checked")
            }
            defer { client.stop() }
            return try await client.inspectStorage(sharedLibrary: URL(fileURLWithPath: "/Library"), virtualMemory: URL(fileURLWithPath: "/System/Volumes/VM"), includeOtherStorage: includeOtherStorage)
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
    let close: () -> Void
    @ObservedObject var model: StorageReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "System Data", subtitle: "A clearer view of the storage behind your apps.") {
                Button("Scan Again") { model.refresh(model.includeOtherStorage) }.disabled(model.scanning)
                Button("Review Cleanup", action: openCleanup)
            }
            Toggle("Scan other Library storage", isOn: $model.includeOtherStorage)
                .toggleStyle(.checkbox)
                .onChange(of: model.includeOtherStorage) { _ in model.scrollOffset = 0; model.refresh(model.includeOtherStorage) }
            if model.scanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.progress).lineLimit(1)
                    Spacer()
                    Button("Cancel", action: model.cancel)
                }
            }
            if let date = model.scannedAt {
                Text("\(scannedLabel(date))\(model.stale ? (model.scanning ? " · Updating" : " · Needs refresh") : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.cancelled { Text("Inspection canceled. Previous results, if any, are retained.").font(.callout) }
            if let error = model.error { Text(error).foregroundStyle(.secondary) }
            if let report = model.report {
                Text(report.sizingNote).font(.caption).foregroundStyle(.secondary)
                if report.budgetExhausted || report.cancelled {
                    Text("This inspection is incomplete. The results show only the storage that was checked.").foregroundStyle(.orange)
                }
                List {
                    Section("Known cache locations · file lengths") {
                        if report.caches.isEmpty { Text("No recognized cache locations found.") }
                        ForEach(report.caches) { candidate in
                            HStack(spacing: 12) {
                                FileIcon(url: URL(fileURLWithPath: candidate.path), size: 28)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(candidate.headline).fontWeight(.medium)
                                    if let more = candidate.remainder { Text(more).font(.callout).foregroundStyle(.secondary) }
                                    Text(candidate.path).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(candidate.path)
                                    if !candidate.measurement.complete { Text("Incomplete measurement").font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                Text(size(candidate.measurement.logicalBytes)).monospacedDigit()
                            }.padding(.vertical, 4)
                        }
                    }
                    if !report.storageDetails.isEmpty {
                        Section("App and system storage · allocated blocks") {
                            ForEach(report.storageDetails) { item in storageRow(item) }
                        }
                    }
                    if model.includeOtherStorage {
                        Section("Storage by item · allocated blocks, largest first") {
                            if report.findings.isEmpty { Text("No measured items in these locations.") }
                            ForEach(report.findings) { item in storageRow(item) }
                        }
                    }
                    if !report.issues.isEmpty || report.omittedIssueCount > 0 {
                        Section("Scan limits") {
                            ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                                Text("\(issue.path) — \(issue.detail)").font(.caption).textSelection(.enabled)
                            }
                            if report.omittedIssueCount > 0 { Text("\(report.omittedIssueCount) additional issues omitted.") }
                        }
                    }
                }
                .background(RememberScroll(offset: Binding(get: { model.scrollOffset }, set: { model.scrollOffset = $0 })))
                Text("Storage inspection does not select anything for removal. Review Cleanup checks current eligibility before moving caches.")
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
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name).fontWeight(.medium)
                Text(item.description).font(.callout).foregroundStyle(.secondary)
                Text(item.path).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer()
            Text("\(size(item.measurement.allocatedBytes))\(item.measurement.complete ? "" : " · Incomplete")").monospacedDigit()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }.buttonStyle(.bordered)
        }.padding(.vertical, 4)
    }

    private func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file) }
}
