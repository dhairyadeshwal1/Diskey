import AppKit
import DiskeyCore
import SwiftUI

struct SystemReview: View {
    let onlyCleanup: Bool
    let openTrash: () -> Void
    let close: () -> Void
    @State private var report: SystemReport?
    @State private var selected = Set<URL>()
    @State private var location = ""
    @State private var count = 0
    @State private var generation = UUID()
    @State private var includeOtherStorage = false
    @State private var pendingReview: CleanupSelection?
    @State private var cleanupProgress: String?
    @State private var outcome = ""
    @State private var removedPaths = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(onlyCleanup ? "Cleanup" : "System Data").font(.title.bold())
                Spacer()
                if report != nil {
                    Button("Scan Again") { restart() }
                }
                Button("Review Trash", action: openTrash)
                Button(report == nil ? "Cancel" : "Back", action: close)
            }
            if !outcome.isEmpty { Text(outcome).textSelection(.enabled) }
            if let report {
                Text("Cleanup sizes add up file lengths. App and system storage shows allocated space. Actual recovery can differ.")
                    .foregroundStyle(.secondary)
                if !onlyCleanup {
                    Toggle("Scan other Library storage", isOn: $includeOtherStorage)
                        .toggleStyle(.checkbox)
                        .onChange(of: includeOtherStorage) { _ in restart() }
                }
                List {
                    Section("Review for cleanup") {
                        if report.candidates.isEmpty {
                            Text("No recognized cleanup candidates found.")
                        }
                        ForEach(report.candidates) { candidate in
                            HStack {
                                Toggle(isOn: Binding(get: { selected.contains(candidate.id) }, set: { checked in
                                    if checked { selected.insert(candidate.id) }
                                    else { selected.remove(candidate.id) }
                                })) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(candidate.name) · \(size(candidate.item.bytes))").bold()
                                        Text(candidate.explanation)
                                        Text(candidate.item.url.path).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)
                                Spacer()
                                Button("Review…") { review([candidate]) }.buttonStyle(.bordered)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if !report.storageDetails.isEmpty {
                        Section("App and system storage") {
                            ForEach(report.storageDetails) { detail in storageRow(detail) }
                        }
                    }
                    if includeOtherStorage {
                        Section("Storage by item · largest first") {
                            if report.findings.isEmpty { Text("No measured items in these locations.") }
                            ForEach(report.findings) { item in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(item.name)
                                        Text(item.url.path).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(size(item.bytes) + (item.isIncomplete ? " · Incomplete" : ""))
                                }
                            }
                        }
                    }
                    if !report.notes.isEmpty {
                        Section("Scan limits") {
                            ForEach(report.notes, id: \.self) { Text($0) }
                        }
                    }
                }
                HStack {
                    Text("\(report.candidates.count.formatted()) eligible · \(size(report.cleanupBytes))")
                    Spacer()
                    Button("Review Selected (\(selected.count))") {
                        review(report.candidates.filter { selected.contains($0.id) })
                    }
                    .disabled(selected.isEmpty)
                    Button("Delete All…") { review(report.candidates) }
                        .buttonStyle(.borderedProminent)
                        .disabled(report.candidates.isEmpty)
                }
            } else {
                Spacer()
                ProgressView(onlyCleanup ? "Checking known cleanup locations…" : "Scanning System Data…")
                    .frame(maxWidth: .infinity)
                Text(location).lineLimit(2).frame(maxWidth: .infinity)
                Text("\(count.formatted()) items checked").frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding()
        .disabled(cleanupProgress != nil)
        .overlay {
            if let cleanupProgress { ProgressView(cleanupProgress).padding().background(.regularMaterial) }
        }
        .task(id: generation) { await discover() }
        .sheet(item: $pendingReview) { selection in
            CacheCleanupConfirmation(items: selection.items) { permanently in
                pendingReview = nil
                clean(selection.items, permanently: permanently)
            }
        }
    }

    private func storageRow(_ detail: StorageDetail) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                let amount = detail.item.isIncomplete
                    ? (detail.item.bytes == 0 ? "Size unavailable" : "\(size(detail.item.bytes)) measured")
                    : size(detail.item.bytes)
                Text("\(detail.name) · \(amount)").bold()
                Text(detail.action)
                Text(detail.item.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if let removal = detail.removal {
                Button("Delete…") { review([removal]) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Delete \(detail.name)")
            }
        }
        .padding(.vertical, 4)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }

    private func restart() {
        selected.removeAll()
        removedPaths.removeAll()
        report = nil
        count = 0
        location = ""
        generation = UUID()
    }

    @MainActor private func discover() async {
        let id = generation
        let scanOtherStorage = includeOtherStorage
        let worker = Task.detached(priority: .utility) {
            try SystemScan().discover(onlyCleanup: onlyCleanup, includeOtherStorage: scanOtherStorage) { path, total in
                Task { @MainActor in
                    guard generation == id, report == nil else { return }
                    location = path
                    count = total
                }
            }
        }
        await withTaskCancellationHandler {
            guard var result = try? await worker.value, !Task.isCancelled, generation == id else { return }
            result.removeItems(at: removedPaths)
            report = result
            selected.formIntersection(result.candidates.map(\.id))
        } onCancel: { worker.cancel() }
    }

    private func review(_ items: [CleanupCandidate]) {
        guard !items.isEmpty else { return }
        pendingReview = CleanupSelection(items: items)
    }

    @MainActor private func clean(_ items: [CleanupCandidate], permanently: Bool) {
        guard cleanupProgress == nil, !items.isEmpty else { return }
        outcome = ""
        cleanupProgress = "Preparing cleanup…"
        Task {
            let apps = Set(items.compactMap(\.quitApplication))
            let requested = apps.filter { app in
                !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier).isEmpty
            }
            if !requested.isEmpty {
                cleanupProgress = "Waiting for \(requested.map(\.name).sorted().joined(separator: ", ")) to quit…"
                for app in requested {
                    for running in NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier) {
                        _ = running.terminate()
                    }
                }
                let deadline = ContinuousClock.now + .seconds(20)
                while ContinuousClock.now < deadline,
                      requested.contains(where: { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundleIdentifier).isEmpty }) {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            var removed = 0
            var failures: [String] = []
            for item in items {
                if let app = item.quitApplication,
                   !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier).isEmpty {
                    failures.append("\(item.name): \(app.name) stayed open. Finish any save prompt and retry.")
                    continue
                }
                cleanupProgress = "Cleaning \(item.name)…"
                let appQuit = item.quitApplication.map { requested.contains($0) } ?? false
                let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        let scan = SystemScan()
                        if permanently { try scan.deletePermanently(item, afterQuittingApp: appQuit) }
                        else { try scan.moveToTrash(item, afterQuittingApp: appQuit) }
                        return nil
                    } catch { return "\(item.id.path): \(error.localizedDescription)" }
                }.value
                if let failure {
                    failures.append(failure)
                } else {
                    let path = item.id.path
                    removedPaths.insert(path)
                    report?.removeItems(at: [path])
                    selected.remove(item.id)
                    removed += 1
                }
            }
            let summary = permanently
                ? "Permanently deleted \(removed) of \(items.count) selected."
                : "Moved \(removed) of \(items.count) selected to Trash."
            outcome = ([summary] + failures).joined(separator: "\n")
            cleanupProgress = nil
            generation = UUID()
        }
    }
}

private struct CleanupSelection: Identifiable {
    let id = UUID()
    let items: [CleanupCandidate]
}

private struct CacheCleanupConfirmation: View {
    let items: [CleanupCandidate]
    let clean: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmPermanent = false
    private var canMoveToTrash: Bool { items.allSatisfy(\.canMoveToTrash) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review \(items.count.formatted()) cleanup items").font(.title2.bold())
            List(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(item.name) · \(ByteCountFormatter.string(fromByteCount: item.item.bytes, countStyle: .decimal))").bold()
                    Text(item.id.path).textSelection(.enabled)
                    Text(item.explanation).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            let appNames = Set(items.compactMap { $0.quitApplication?.name }).sorted()
            if !appNames.isEmpty {
                Text("Diskey will ask these apps to quit if they’re running: \(appNames.joined(separator: ", ")). Save prompts may appear.")
                    .foregroundStyle(.secondary)
            }
            if !canMoveToTrash {
                Text("Xcode’s Simulator service will remove the shared cache files.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if canMoveToTrash {
                    Button("Move to Trash") { clean(false) }
                }
                Button("Delete Permanently…") { confirmPermanent = true }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 630, height: 380)
        .alert("Permanently delete \(items.count.formatted()) reviewed items?", isPresented: $confirmPermanent) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Permanently", role: .destructive) { clean(true) }
        } message: {
            Text("The reviewed data will be permanently deleted. You can’t undo this action.")
        }
    }
}
