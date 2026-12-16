import AppKit
import DiskeyCore
import SwiftUI

struct LargeItemsScope: Equatable {}

@MainActor
final class LargeItemsModel: RetainedScan<LargeItemsScope, EngineLargeReport> {
    @Published var selected = Set<String>()
    @Published private(set) var removed = Set<String>()
    @Published private(set) var moving = false
    @Published var confirming = false
    @Published var notice: String?
    var didMutate: (([String]) -> Void)?
    private var mutationTask: Task<Void, Never>?

    init(coordinator: ScanCoordinator, scanOperation: Operation? = nil) {
        super.init(coordinator: coordinator, operation: scanOperation ?? { _, progress in
            guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else { throw CocoaError(.fileNoSuchFile) }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let client = EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: home, applicationRoots: []) { update in
                progress("Measuring large items · \(update.visitedEntries.formatted()) items checked")
            }
            defer { client.stop() }
            return try await client.findLargeItems(applicationRoots: [URL(fileURLWithPath: "/Applications")])
        })
    }

    func scan() {
        selected = []
        removed = []
        notice = nil
        refresh(LargeItemsScope())
    }

    func ensure() { ensure(LargeItemsScope()) }

    var items: [EngineLargeItem] { (value?.items ?? []).filter { !removed.contains($0.path) } }
    var totalSize: UInt64 { totalBytes(items.map(\.measurement.logicalBytes)) }
    var selectedBytes: UInt64 { totalBytes(items.filter { selected.contains($0.path) }.map(\.measurement.logicalBytes)) }

    func toggle(_ item: EngineLargeItem) {
        guard !moving, item.removable else { return }
        if !selected.insert(item.path).inserted { selected.remove(item.path) }
    }

    func moveSelected() {
        guard !moving, !selected.isEmpty else { return }
        let request = selected, items = items, home = FileManager.default.homeDirectoryForCurrentUser
        moving = true
        notice = "Moving \(plural(request.count, "item")) to Trash…"
        mutationTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { LargeItemRemoval.trash(request, in: items, home: home) }.value
            guard let self else { return }
            let moved = outcome.moved.map(\.path)
            self.removed.formUnion(moved)
            self.selected.subtract(moved)
            self.moving = false
            let size = formattedBytes(totalBytes(outcome.moved.map(\.measurement.logicalBytes)))
            if outcome.failures.isEmpty {
                self.notice = "Moved \(plural(moved.count, "item")) to Trash (\(size)). Empty the Trash to free the space."
            } else {
                let first = outcome.failures[0]
                self.notice = "Moved \(plural(moved.count, "item")) to Trash. \(plural(outcome.failures.count, "item")) stayed: \(abbreviatedPath(first.path)) — \(first.reason)"
            }
            if !moved.isEmpty { self.didMutate?(moved) }
        }
    }

    func shutdown() {
        cancel()
        mutationTask?.cancel()
    }
}

struct LargeItemsView: View {
    @ObservedObject var model: LargeItemsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "Large Items", subtitle: "Old installers, AI models, backups and virtual machines. You decide what goes.") {
                Button { model.scan() } label: { Label(model.value == nil ? "Scan" : "Scan Again", systemImage: "arrow.clockwise") }
                    .disabled(model.scanning || model.moving).keyboardShortcut("r")
            }
            if model.scanning { StatusRow(text: model.progress, cancel: model.cancel) }
            if let date = model.scannedAt { LastScanned(date: date, note: model.stale ? "Needs refresh" : nil) }
            if model.cancelled { Notice(text: "Search canceled. Previous results, if any, are retained.") }
            if let notice = model.notice { Notice(text: notice) }
            if let report = model.value {
                results(report)
            } else if let error = model.error {
                QuietState(symbol: "exclamationmark.triangle", title: "The search couldn’t finish", detail: error)
            } else {
                QuietState(symbol: "shippingbox", title: model.scanning ? "Measuring large items" : "Find large items",
                           detail: "Diskey checks Downloads and Desktop for old installers, and the usual places for AI models, device backups, simulators and virtual machines.")
            }
        }
        .padding(28)
        .onAppear { model.ensure() }
        .alert("Move \(plural(model.selected.count, "item")) to Trash?", isPresented: $model.confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive, action: model.moveSelected)
        } message: {
            Text("These aren’t caches: nothing recreates them on its own. They stay in Trash until you empty it, so you can put them back.")
        }
    }

    @ViewBuilder private func results(_ report: EngineLargeReport) -> some View {
        let items = model.items
        if report.cancelled || !report.issues.isEmpty {
            Notice(text: "Some folders couldn’t be checked. Results include only what Diskey could read.", symbol: "exclamationmark.triangle", tint: .orange)
        }
        if !report.localSnapshots.isEmpty {
            Notice(text: "macOS is keeping \(plural(report.localSnapshots.count, "Time Machine snapshot")) on this disk. It removes them on its own when space runs low.", symbol: "clock.arrow.circlepath")
        }
        if items.isEmpty {
            QuietState(symbol: "checkmark.circle", title: "No large items found",
                       detail: "No old installers, AI models, device backups, simulators or virtual machines are taking up space.")
        } else {
            Text("\(plural(items.count, "item")) · \(formattedBytes(model.totalSize))").font(.headline).monospacedDigit()
            List(items) { row($0) }.cardList()
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.selected.isEmpty ? "Nothing selected" : "\(plural(model.selected.count, "item")) selected · \(formattedBytes(model.selectedBytes))")
                        .font(.headline).monospacedDigit()
                    Text("Nothing here is selected for you. Items without a checkbox are managed by another app.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Move to Trash…") { model.confirming = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.selected.isEmpty || model.moving)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .card()
        }
    }

    private func row(_ item: EngineLargeItem) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { model.selected.contains(item.path) }, set: { _ in model.toggle(item) }))
                .labelsHidden().disabled(model.moving).opacity(item.removable ? 1 : 0).allowsHitTesting(item.removable)
                .accessibilityHidden(!item.removable).accessibilityLabel("Select \(item.title)")
            FileIcon(url: URL(fileURLWithPath: item.path), size: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(item.kindTitle).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Text(item.removable ? "\(abbreviatedPath(item.path))\(lastChanged(item))" : item.advice)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.help(item.advice)
            Spacer(minLength: 8)
            Text(formattedBytes(item.measurement.logicalBytes)).monospacedDigit().foregroundStyle(.secondary)
            RevealButton(url: URL(fileURLWithPath: item.path))
        }.padding(.vertical, 4)
    }

    private func lastChanged(_ item: EngineLargeItem) -> String {
        guard let seconds = item.measurement.newestModifiedUnixSeconds else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return " · Last changed \(formatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(seconds)), relativeTo: Date()))"
    }
}
