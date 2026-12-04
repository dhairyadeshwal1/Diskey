import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class EngineReviewModel: ObservableObject {
    @Published var report: EngineReport?
    @Published var selected = Set<String>()
    @Published var busy: String?
    @Published var error: String?
    @Published var plan: [EngineCandidate]?
    @Published var recovery: [EngineRecoveryItem]?
    @Published var receipt: EngineReceipt?
    private var client: EngineClient?
    private var generation = UUID()
    private var connected = false

    func start() {
        stop()
        let generation = UUID()
        self.generation = generation
        let directory = Bundle.main.executableURL!.deletingLastPathComponent()
        let home = FileManager.default.homeDirectoryForCurrentUser
        var roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications")]
        let userApps = home.appendingPathComponent("Applications")
        if FileManager.default.fileExists(atPath: userApps.path) { roots.append(userApps) }
        let client = EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: home, applicationRoots: roots) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, self.busy != nil else { return }
                self.busy = "\(progress.phase.replacingOccurrences(of: "_", with: " ").capitalized) · \(progress.visitedEntries.formatted()) entries checked"
            }
        }
        self.client = client
        busy = "Inspecting applications and cache contents…"
        Task {
            do {
                let response = try await client.start()
                guard self.generation == generation else { return }
                report = response.report
                connected = true
            } catch {
                guard self.generation == generation else { return }
                self.error = error.localizedDescription
            }
            busy = nil
        }
    }

    func prepare() {
        guard let report else { return }
        let indices = report.candidates.indices.filter { selected.contains(report.candidates[$0].id) }
        send(.prepare(indices)) { self.plan = $0.candidates }
    }

    func quarantine() {
        plan = nil
        send(.quarantine) { response in
            self.receipt = response.receipt
            self.selected = []
            self.report = nil
        }
    }

    func rescan() { selected = []; receipt = nil; if !connected { start() } else { send(.rescan) { self.report = $0.report } } }
    func showRecovery() { send(.recovery) { self.recovery = $0.items } }
    func restore(_ id: String) { send(.restore(id)) { _ in self.showRecovery() }; report = nil }
    func trash(_ id: String) { send(.trash(id)) { _ in self.showRecovery() } }
    func cancelPlan() { plan = nil; send(.cancelPlan) { _ in } }
    func stop() { generation = UUID(); client?.stop(); client = nil; busy = nil; connected = false }

    private func send(_ command: EngineCommand, received: @escaping (EngineResponse) -> Void) {
        guard busy == nil, let client else { return }
        busy = "Checking and processing your request…"
        let generation = self.generation
        Task {
            do {
                let response = try await client.send(command)
                guard self.generation == generation else { return }
                busy = nil
                received(response)
            } catch {
                guard self.generation == generation else { return }
                busy = nil
                self.error = error.localizedDescription
            }
        }
    }
}

struct EngineReview: View {
    let close: () -> Void
    @StateObject private var model = EngineReviewModel()
    @State private var filter = "all"
    @State private var query = ""
    @State private var focused: String?
    @State private var confirmTrash: EngineRecoveryItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeading(title: "Cleanup", subtitle: "A considered cleanup. Every item is yours to review.") {
                Button { model.showRecovery() } label: { Label("Recovery", systemImage: "clock.arrow.circlepath") }
                    .disabled(model.busy != nil)
                Button { model.rescan() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.busy != nil).help("Scan again").accessibilityLabel("Scan again")
            }
            if let busy = model.busy {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { model.stop(); close() }
                }
            }
            if let report = model.report {
                reportView(report)
            } else if let receipt = model.receipt {
                Label(receipt.interrupted ? "Review the interrupted operation" : "Your cleanup has been recorded", systemImage: "checkmark.circle")
                    .font(.title2.weight(.semibold))
                List(receipt.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.original)
                        Text(item.detail).font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 6)
                }
                Text("Open Recovery to check each item, restore it, or move eligible items to Trash. Recovery still uses disk space.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if model.busy != nil {
                QuietState(symbol: "sparkles", title: "Getting the full picture", detail: "Checking recognized caches, installed apps, and possible leftovers. Your files stay where they are.")
            } else {
                QuietState(symbol: "arrow.clockwise", title: "Ready for another look", detail: "Scan again to review current caches and possible leftovers.")
            }
        }
        .padding(28)
        .task { model.start() }
        .onDisappear { model.stop() }
        .alert("Engine could not finish", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button("OK") { model.error = nil } } message: { Text(model.error ?? "") }
        .sheet(isPresented: Binding(get: { model.plan != nil }, set: { if !$0 { model.cancelPlan() } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Move selected caches to Recovery?").font(.title2)
                Text("The engine rechecks activity and file changes before each move. You can restore these items or move them to Trash afterward. This step does not reclaim disk space.")
                List(model.plan ?? []) { candidate in VStack(alignment: .leading) { Text(candidate.path); Text("\(bytes(candidate.measurement.logicalBytes)) · \(candidate.consequences)").font(.caption) } }
                HStack { Button("Cancel", action: model.cancelPlan); Spacer(); Button("Move to Recovery", action: model.quarantine).buttonStyle(.borderedProminent) }
            }.padding().frame(width: 650, height: 420)
        }
        .sheet(isPresented: Binding(get: { model.recovery != nil }, set: { if !$0 { model.recovery = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                HStack { Text("Recovery").font(.title2); Spacer(); Button("Refresh", action: model.showRecovery).disabled(model.busy != nil); Button("Done") { model.recovery = nil } }
                Text("Restore never replaces an existing file. Items in Trash can only be restored while they still exist there. Moving an item to Trash does not permanently delete it.")
                if model.busy != nil { ProgressView() }
                if model.recovery?.isEmpty == true {
                    QuietState(symbol: "clock.arrow.circlepath", title: "No recovery items", detail: "Caches moved to Recovery will appear here so you can restore them or move them to Trash.")
                }
                List(model.recovery ?? []) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.original)
                        Text("\(item.state.replacingOccurrences(of: "_", with: " ")) · \(item.detail)").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(item.stored)]) }
                            if item.canRestore { Button("Restore") { model.restore(item.id) }.disabled(model.busy != nil) }
                            if item.state == "quarantined" { Button("Move to Trash") { confirmTrash = item }.disabled(model.busy != nil) }
                        }
                    }
                }
            }.padding().frame(width: 700, height: 450)
            .alert("Move this recovery item to macOS Trash?", isPresented: Binding(get: { confirmTrash != nil }, set: { if !$0 { confirmTrash = nil } })) {
                Button("Cancel", role: .cancel) { confirmTrash = nil }
                Button("Move to Trash") { if let item = confirmTrash { model.trash(item.id) }; confirmTrash = nil }
            } message: { Text(confirmTrash?.original ?? "") }
        }
    }

    private func filtered(_ report: EngineReport) -> [EngineCandidate] {
        report.candidates.filter { item in
            (filter == "all" || (filter == "leftovers" ? item.kind == "possible_app_leftover" : item.kind == "recognized_cache")) &&
            (query.isEmpty || item.path.localizedCaseInsensitiveContains(query) || item.explanation.localizedCaseInsensitiveContains(query))
        }
    }

    @ViewBuilder private func reportView(_ report: EngineReport) -> some View {
        if report.budgetExhausted || report.cancelled {
            Label("Incomplete scan. Cleanup is unavailable until a complete scan finishes.", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        }
        if report.inventory?.readable == false {
            Label("Some apps couldn’t be checked. Possible leftovers may be missing from these results.", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary)
        }
        HStack(spacing: 16) {
            Picker("Show", selection: $filter) {
                Text("All Items").tag("all")
                Text("Caches").tag("caches")
                Text("Leftovers").tag("leftovers")
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 310)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter results", text: $query).textFieldStyle(.plain)
            }
            .padding(7)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: 220)
        }
        let visible = filtered(report)
        if report.candidates.isEmpty {
            QuietState(symbol: "checkmark.circle", title: "Nothing to review here", detail: "No recognized caches or possible leftovers were found in the locations checked.")
        } else {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    if visible.isEmpty {
                        QuietState(symbol: "magnifyingglass", title: "No matching items", detail: "Try a different name or show all items.")
                            .frame(minWidth: 300)
                    } else {
                        List(visible, selection: $focused) { candidate in
                            candidateRow(candidate, report: report).tag(candidate.id)
                        }.listStyle(.inset).frame(minWidth: 300)
                    }
                    Divider()
                    ScrollView {
                        if let candidate = report.candidates.first(where: { $0.id == focused }) {
                            candidateDetails(candidate)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "doc.text.magnifyingglass").font(.system(size: 28, weight: .light))
                                Text("A closer look").font(.headline)
                                Text("Select a row to see why it was found and what removing it would affect.")
                                    .font(.callout).multilineTextAlignment(.center)
                            }.foregroundStyle(.secondary).padding(24).padding(.top, 44)
                        }
                    }.frame(minWidth: 230, idealWidth: 260, maxWidth: 300)
                }
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.08)))
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        if !report.issues.isEmpty || report.omittedIssueCount > 0 {
            DisclosureGroup("Scan limits · \(report.issues.count) reported\(report.omittedIssueCount > 0 ? " + more" : "")") {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                            Text("\(issue.path): \(issue.detail)").font(.caption).textSelection(.enabled)
                        }
                    }
                }.frame(maxHeight: 100)
            }.font(.callout).foregroundStyle(.secondary)
        }
        Divider()
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.selected.isEmpty ? "Nothing selected" : "\(model.selected.count) item\(model.selected.count == 1 ? "" : "s") selected").fontWeight(.medium)
                let hidden = model.selected.subtracting(Set(visible.map(\.id))).count
                Text(hidden > 0 ? "\(hidden) selected item\(hidden == 1 ? " is" : "s are") hidden by your filters." : "File sizes aren’t guaranteed recovered space.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Review Selected…", action: model.prepare)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.selected.isEmpty || model.busy != nil || report.budgetExhausted || report.cancelled)
        }
    }

    private func candidateRow(_ candidate: EngineCandidate, report: EngineReport) -> some View {
        HStack(spacing: 10) {
            Toggle("Select \(candidate.path)", isOn: Binding(
                get: { model.selected.contains(candidate.id) },
                set: { if $0 { model.selected.insert(candidate.id) } else { model.selected.remove(candidate.id) } }
            ))
            .toggleStyle(.checkbox).labelsHidden()
            .disabled(!candidate.canQuarantine || model.busy != nil || report.budgetExhausted || report.cancelled)
            Image(systemName: candidate.kind == "possible_app_leftover" ? "app.dashed" : "folder")
                .foregroundStyle(Color.accentColor).font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(URL(fileURLWithPath: candidate.path).lastPathComponent).fontWeight(.medium).lineLimit(1)
                Text(candidate.path.replacingOccurrences(of: NSHomeDirectory() + "/", with: "~/"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text(status(candidate)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(bytes(candidate.measurement.logicalBytes)).font(.callout).monospacedDigit()
        }.padding(.vertical, 7).help(candidate.path)
    }

    private func candidateDetails(_ candidate: EngineCandidate) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: candidate.kind == "possible_app_leftover" ? "app.dashed" : "folder")
                .font(.system(size: 32, weight: .light)).foregroundStyle(Color.accentColor)
            Text(URL(fileURLWithPath: candidate.path).lastPathComponent).font(.title3.weight(.semibold)).textSelection(.enabled)
            Text(status(candidate)).font(.callout).foregroundStyle(.secondary)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Why it’s here").font(.headline)
                Text(candidate.explanation).font(.callout)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Before removing").font(.headline)
                Text(candidate.consequences).font(.callout)
            }
            Divider()
            LabeledContent("File size", value: bytes(candidate.measurement.logicalBytes))
            LabeledContent("On disk", value: bytes(candidate.measurement.allocatedBytes))
            if !candidate.measurement.complete {
                Label("Measurement incomplete", systemImage: "exclamationmark.triangle").font(.caption)
            }
            Text(candidate.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: candidate.path)]) }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ candidate: EngineCandidate) -> String {
        if candidate.kind == "possible_app_leftover" { return "Possible leftover · review only" }
        if candidate.activity == "running" { return "App is running · review only" }
        if candidate.activity == "unknown" { return "Activity not verified · review only" }
        if !candidate.canQuarantine { return "Review only" }
        return "Rebuildable cache"
    }

    private func bytes(_ count: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file) }
}
