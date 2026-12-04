import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class StorageReviewModel: ObservableObject {
    @Published private(set) var report: EngineStorageReport?
    @Published private(set) var progress = "Preparing storage inspection…"
    @Published private(set) var scanning = false
    @Published private(set) var error: String?
    private var client: EngineClient?
    private var generation = UUID()

    func scan(includeOtherStorage: Bool) async {
        stop()
        let generation = UUID()
        self.generation = generation
        report = nil
        error = nil
        scanning = true
        progress = "Checking known storage locations…"
        guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else {
            error = "Could not locate the engine executable."
            scanning = false
            return
        }
        let client = EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: FileManager.default.homeDirectoryForCurrentUser, applicationRoots: []) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, self.scanning else { return }
                self.progress = "\(progress.phase.replacingOccurrences(of: "_", with: " ").capitalized) · \(progress.visitedEntries.formatted()) entries checked"
            }
        }
        self.client = client
        defer { client.stop() }
        do {
            let result = try await client.inspectStorage(sharedLibrary: URL(fileURLWithPath: "/Library"), virtualMemory: URL(fileURLWithPath: "/System/Volumes/VM"), includeOtherStorage: includeOtherStorage)
            guard self.generation == generation, !Task.isCancelled else { return }
            report = result
        } catch {
            guard self.generation == generation, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        scanning = false
    }

    func stop() { generation = UUID(); client?.stop(); client = nil; scanning = false }
}

struct SystemReview: View {
    let openCleanup: () -> Void
    let openTrash: () -> Void
    let close: () -> Void
    @StateObject private var model = StorageReviewModel()
    @State private var generation = UUID()
    @State private var includeOtherStorage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "System Data", subtitle: "A clearer view of the storage behind your apps.") {
                Button("Scan Again") { generation = UUID() }.disabled(model.scanning)
                Button("Review Cleanup", action: openCleanup)
            }
            Toggle("Scan other Library storage", isOn: $includeOtherStorage)
                .toggleStyle(.checkbox)
                .onChange(of: includeOtherStorage) { _ in generation = UUID() }
            if let report = model.report {
                Text(report.sizingNote).font(.caption).foregroundStyle(.secondary)
                if report.budgetExhausted || report.cancelled {
                    Text("This inspection is incomplete. The results show only the storage that was checked.").foregroundStyle(.orange)
                }
                List {
                    Section("Known cache locations · file lengths") {
                        if report.caches.isEmpty { Text("No recognized cache locations found.") }
                        ForEach(report.caches) { candidate in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(candidate.explanation).fontWeight(.medium)
                                    Spacer()
                                    Text(size(candidate.measurement.logicalBytes)).monospacedDigit()
                                }
                                Text(candidate.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(candidate.path)
                                if !candidate.measurement.complete { Text("Incomplete measurement").font(.caption).foregroundStyle(.secondary) }
                            }.padding(.vertical, 4)
                        }
                    }
                    if !report.storageDetails.isEmpty {
                        Section("App and system storage · allocated blocks") {
                            ForEach(report.storageDetails) { item in storageRow(item) }
                        }
                    }
                    if includeOtherStorage {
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
                Text("Storage inspection does not select anything for removal. Review Cleanup checks current eligibility before moving caches.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let error = model.error {
                QuietState(symbol: "exclamationmark.triangle", title: "Inspection couldn’t finish", detail: error)
                Button("Try Again") { generation = UUID() }
            } else {
                Spacer()
                ProgressView(model.progress).frame(maxWidth: .infinity)
                HStack { Spacer(); Button("Cancel") { model.stop(); close() }; Spacer() }
                Spacer()
            }
        }
        .padding(28)
        .task(id: generation) { await model.scan(includeOtherStorage: includeOtherStorage) }
        .onDisappear { model.stop() }
    }

    private func storageRow(_ item: EngineStorageItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive").foregroundStyle(Color.accentColor).font(.title2).frame(width: 30)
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
