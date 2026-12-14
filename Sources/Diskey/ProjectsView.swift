import AppKit
import DiskeyCore
import SwiftUI

struct ProjectScope: Equatable {}

@MainActor
final class ProjectsModel: RetainedScan<ProjectScope, EngineExplorationReport> {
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
                progress("Looking through your projects · \(update.visitedEntries.formatted()) items checked")
            }
            defer { client.stop() }
            return try await client.findProjects(root: home, exclusions: ["Library", ".Trash", "Applications"])
        })
    }

    func scan() {
        selected = []
        removed = []
        notice = nil
        refresh(ProjectScope())
    }

    func ensure() { ensure(ProjectScope()) }

    var artifacts: [EngineProjectArtifact] {
        (value?.projectArtifacts ?? []).filter { !removed.contains($0.path) && $0.measurement.logicalBytes > 0 }
            .sorted { ($0.measurement.logicalBytes, $1.path) > ($1.measurement.logicalBytes, $0.path) }
    }
    var totalSize: UInt64 { totalBytes(artifacts.map(\.measurement.logicalBytes)) }
    var selectable: [EngineProjectArtifact] { artifacts.filter(canSelect) }
    var selectedBytes: UInt64 { totalBytes(artifacts.filter { selected.contains($0.path) }.map(\.measurement.logicalBytes)) }

    // Links inside a build folder leave its size incomplete; the folder itself still moves as one item.
    func canSelect(_ artifact: EngineProjectArtifact) -> Bool { artifact.activity != "running" }

    func toggle(_ artifact: EngineProjectArtifact) {
        guard !moving, canSelect(artifact) else { return }
        if !selected.insert(artifact.path).inserted { selected.remove(artifact.path) }
    }

    func toggleAll() {
        guard !moving else { return }
        selected = selected.count == selectable.count ? [] : Set(selectable.map(\.path))
    }

    func moveSelected() {
        guard !moving, !selected.isEmpty else { return }
        let request = selected, artifacts = artifacts
        moving = true
        notice = "Moving \(plural(request.count, "folder")) to Trash…"
        mutationTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { ProjectRemoval.trash(request, in: artifacts) }.value
            guard let self else { return }
            let moved = outcome.moved.map(\.path)
            self.removed.formUnion(moved)
            self.selected.subtract(moved)
            self.moving = false
            let size = formattedBytes(totalBytes(outcome.moved.map(\.measurement.logicalBytes)))
            if outcome.failures.isEmpty {
                self.notice = "Moved \(plural(moved.count, "folder")) to Trash (\(size)). Empty the Trash to free the space."
            } else {
                let first = outcome.failures[0]
                self.notice = "Moved \(plural(moved.count, "folder")) to Trash. \(plural(outcome.failures.count, "folder")) stayed: \(abbreviatedPath(first.path)) — \(first.reason)"
            }
            if !moved.isEmpty { self.didMutate?(moved) }
        }
    }

    func shutdown() {
        cancel()
        mutationTask?.cancel()
    }
}

struct ProjectsView: View {
    @ObservedObject var model: ProjectsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageHeading(title: "Project Builds", subtitle: "Build folders and downloaded packages your coding projects can recreate.") {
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
                QuietState(symbol: "hammer", title: model.scanning ? "Looking through your projects" : "Find project build folders",
                           detail: "Diskey looks in your home folder for folders like node_modules, target and .build that sit next to a project file.")
            }
        }
        .padding(28)
        .onAppear { model.ensure() }
        .alert("Move \(plural(model.selected.count, "folder")) to Trash?", isPresented: $model.confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive, action: model.moveSelected)
        } message: {
            Text("Your projects stay intact. Each one rebuilds or re-downloads its folder the next time you work on it, which takes time and may need the internet. Items stay in Trash until you empty it.")
        }
    }

    @ViewBuilder private func results(_ report: EngineExplorationReport) -> some View {
        let artifacts = model.artifacts
        if report.cancelled || report.issues.contains(where: { $0.kind == "limit_reached" }) {
            Notice(text: "Some folders couldn’t be checked. Results include only what Diskey could read.", symbol: "exclamationmark.triangle", tint: .orange)
        }
        if artifacts.isEmpty {
            QuietState(symbol: "checkmark.circle", title: "No build folders found",
                       detail: "None of the projects in your home folder have build folders taking up space.")
        } else {
            Text("\(plural(artifacts.count, "folder")) · \(formattedBytes(model.totalSize))").font(.headline).monospacedDigit()
            List(artifacts) { row($0) }.cardList()
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.selected.isEmpty ? "Nothing selected" : "\(plural(model.selected.count, "folder")) selected · \(formattedBytes(model.selectedBytes))")
                        .font(.headline).monospacedDigit()
                    Text("Your code is never touched. Only folders your tools can recreate are listed.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.selected.count == model.selectable.count && !model.selected.isEmpty ? "Deselect All" : "Select All") { model.toggleAll() }
                    .keyboardShortcut("a").disabled(model.moving || model.selectable.isEmpty)
                Button("Move to Trash…") { model.confirming = true }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.selected.isEmpty || model.moving)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .card()
        }
    }

    private func row(_ artifact: EngineProjectArtifact) -> some View {
        let selectable = model.canSelect(artifact)
        return HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { model.selected.contains(artifact.path) }, set: { _ in model.toggle(artifact) }))
                .labelsHidden().disabled(!selectable || model.moving)
                .accessibilityLabel("Select \(artifact.title) in \((artifact.project as NSString).lastPathComponent)")
            FileIcon(url: URL(fileURLWithPath: artifact.project), size: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text((artifact.project as NSString).lastPathComponent).fontWeight(.medium)
                    Text(artifact.title).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                Text(selectable ? "\(abbreviatedPath(artifact.path)) · \(lastChanged(artifact))" : "Git is working in this project right now")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.help(artifact.rebuild)
            Spacer(minLength: 8)
            Text(formattedBytes(artifact.measurement.logicalBytes)).monospacedDigit().foregroundStyle(.secondary)
            RevealButton(url: URL(fileURLWithPath: artifact.path))
        }.padding(.vertical, 4)
    }

    private func lastChanged(_ artifact: EngineProjectArtifact) -> String {
        guard let seconds = artifact.measurement.newestModifiedUnixSeconds else { return "" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last changed \(formatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(seconds)), relativeTo: Date()))"
    }
}
