import AppKit
import DiskeyCore
import SwiftUI

@MainActor
protocol EngineServing: AnyObject {
    func start() async throws -> EngineResponse
    func send(_ command: EngineCommand) async throws -> EngineResponse
    func stop()
}

extension EngineClient: EngineServing {}

@MainActor
final class EngineReviewModel: ObservableObject {
    @Published var report: EngineReport?
    @Published var selected = Set<String>()
    @Published var busy: String?
    @Published var error: String?
    @Published var plan: [EngineCandidate]?
    @Published var recovery: [EngineRecoveryItem]?
    @Published var receipt: EngineReceipt?
    private var client: (any EngineServing)?
    private var generation = UUID()
    private var connected = false
    private var attempted = false
    private var scanning = false
    private var mutating = false
    private let makeClient: (@escaping @Sendable (EngineProgress) -> Void) -> any EngineServing
    var scrollOffset: CGFloat = 0
    private var task: Task<Void, Never>?
    private var confirmation = UUID()
    private let coordinator: ScanCoordinator
    @Published var filter = "all"
    @Published var query = ""
    @Published var focused: String?
    @Published private(set) var scannedAt: Date?
    @Published private(set) var stale = false
    var didMutate: (([String]) -> Void)?
    var didStore: ((EngineReport?, Date?) -> Void)?
    private var refreshOnReturn = false

    init(coordinator: ScanCoordinator, makeClient: ((@escaping @Sendable (EngineProgress) -> Void) -> any EngineServing)? = nil) {
        self.coordinator = coordinator
        self.makeClient = makeClient ?? { progress in
            let directory = Bundle.main.executableURL!.deletingLastPathComponent()
            let home = FileManager.default.homeDirectoryForCurrentUser
            var roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications")]
            let userApps = home.appendingPathComponent("Applications")
            if FileManager.default.fileExists(atPath: userApps.path) { roots.append(userApps) }
            return EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: home, applicationRoots: roots, onProgress: progress)
        }
    }

    func ensure() {
        if !attempted { start() }
        else if refreshOnReturn, busy == nil, receipt == nil { rescan() }
    }

    var canSelect: Bool {
        guard let report, busy == nil, !stale else { return false }
        return !report.budgetExhausted && !report.cancelled
    }
    var selectedBytes: UInt64 {
        totalBytes(report?.candidates.filter { selected.contains($0.id) }.map(\.measurement.logicalBytes) ?? [])
    }

    func invalidate(clear: Bool = false) {
        if scanning { stop() }
        stale = true
        selected = []
        dismissReview()
        if clear { report = nil }
        didStore?(nil, nil)
    }

    // Another tool changed files this report covers: keep it visible but unusable, and rescan on return.
    func filesChanged(_ paths: [String]) {
        guard report != nil || scanning else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let covered = [home + "/Library", home + "/Applications", "/Applications", "/Library"] + (report?.candidates.map(\.path) ?? [])
        guard paths.contains(where: { path in covered.contains { PathScope.overlaps($0, path) } }) else { return }
        invalidate()
        refreshOnReturn = true
    }

    // A report saved by an earlier launch is shown for reference only. Selecting and removing stay
    // disabled until this launch's engine session produces its own report.
    @discardableResult
    func restore(_ report: EngineReport, scannedAt: Date) -> Bool {
        guard !attempted, self.report == nil, busy == nil else { return false }
        self.report = report
        self.scannedAt = scannedAt
        stale = true
        return true
    }
    func dismissReview() {
        confirmation = UUID()
        if plan != nil { cancelPlan() }
        recovery = nil
    }

    func start() {
        stop()
        attempted = true
        refreshOnReturn = false
        scanning = true
        error = nil
        let generation = UUID()
        self.generation = generation
        let client = makeClient { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation, self.busy != nil else { return }
                self.busy = "\(progress.phase.replacingOccurrences(of: "_", with: " ").capitalized) · \(progress.visitedEntries.formatted()) entries checked"
            }
        }
        self.client = client
        busy = "Inspecting applications and cache contents…"
        task = Task {
            do {
                let response = try await coordinator.run { try await client.start() }
                guard self.generation == generation else { return }
                report = response.report
                connected = true
                stale = false
                scannedAt = Date()
                didStore?(report, scannedAt)
            } catch {
                guard self.generation == generation else { return }
                self.error = error.localizedDescription
            }
            busy = nil
            scanning = false
        }
    }

    func prepare() {
        guard connected, !stale, let report else { return }
        let confirmation = self.confirmation
        let indices = report.candidates.indices.filter { selected.contains(report.candidates[$0].id) }
        send(.prepare(indices)) {
            guard self.confirmation == confirmation else { self.cancelPlan(); return }
            self.plan = $0.candidates
        }
    }

    func quarantine() {
        guard plan != nil, !stale else { return }
        plan = nil
        send(.quarantine) { response in
            self.receipt = response.receipt
            self.selected = []
            self.report = nil
            self.didStore?(nil, nil)
            self.didMutate?(response.receipt?.items.map(\.original) ?? [])
        }
    }

    func rescan() {
        guard busy == nil else { return }
        selected = []; receipt = nil; error = nil
        refreshOnReturn = false
        if !connected { start() }
        else {
            stale = true
            send(.rescan, scan: true) {
                self.report = $0.report
                self.scannedAt = Date()
                self.stale = false
                self.didStore?(self.report, self.scannedAt)
            }
        }
    }
    func showRecovery() { send(.recovery) { self.recovery = $0.items } }
    func restore(_ id: String) {
        let path = recovery?.first { $0.id == id }?.original
        send(.restore(id)) { _ in
            self.didMutate?(path.map { [$0] } ?? [])
            self.showRecovery()
        }
    }
    func trash(_ id: String) {
        let path = recovery?.first { $0.id == id }?.original
        send(.trash(id)) { _ in
            self.didMutate?(path.map { [$0] } ?? [])
            self.showRecovery()
        }
    }
    func cancelPlan() { plan = nil; send(.cancelPlan) { _ in } }
    func stop() {
        let interruptedMutation = mutating
        mutating = false
        generation = UUID(); confirmation = UUID()
        task?.cancel(); task = nil
        client?.stop(); client = nil; busy = nil; connected = false
        plan = nil; selected = []; stale = report != nil; scanning = false
        if interruptedMutation { didMutate?([]) }
    }

    private func send(_ command: EngineCommand, scan: Bool = false, received: @escaping (EngineResponse) -> Void) {
        guard busy == nil, let client else { return }
        busy = "Checking and processing your request…"
        scanning = scan
        switch command {
        case .quarantine, .restore, .trash: mutating = true
        default: mutating = false
        }
        let generation = self.generation
        task = Task {
            do {
                let response: EngineResponse
                if scan { response = try await coordinator.run { try await client.send(command) } }
                else { response = try await client.send(command) }
                guard self.generation == generation else { return }
                busy = nil
                scanning = false
                mutating = false
                received(response)
            } catch {
                guard self.generation == generation else { return }
                busy = nil
                scanning = false
                mutating = false
                self.error = error.localizedDescription
                switch command {
                case .rescan: client.stop(); connected = false
                case .quarantine, .restore, .trash: self.didMutate?([])
                default: break
                }
            }
        }
    }
}

struct EngineReview: View {
    @ObservedObject var model: EngineReviewModel
    @State private var confirmTrash: EngineRecoveryItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PageHeading(title: "Cleanup", subtitle: "A considered cleanup. Every item is yours to review.") {
                Button { model.showRecovery() } label: { Label("Recovery", systemImage: "clock.arrow.circlepath") }
                    .disabled(model.busy != nil)
                Button { model.rescan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                    .disabled(model.busy != nil).help("Scan again (⌘R)").keyboardShortcut("r")
            }
            if let date = model.scannedAt {
                LastScanned(date: date, note: model.stale ? (model.busy != nil ? "Updating" : "Scan again before cleanup") : nil)
            }
            if let busy = model.busy {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Stop") { model.stop() }
                }
            }
            if let report = model.report {
                reportView(report)
            } else if let receipt = model.receipt {
                receiptView(receipt)
            } else if model.busy != nil {
                QuietState(symbol: "sparkles", title: "Getting the full picture", detail: "Checking recognized caches, installed apps, and possible leftovers. Your files stay where they are.")
            } else {
                VStack(spacing: 0) {
                    QuietState(symbol: "arrow.clockwise", title: "Ready for another look", detail: "Scan again to review current caches and possible leftovers.")
                    Button("Scan Again") { model.rescan() }.controlSize(.large).padding(.bottom, 48)
                }
            }
        }
        .padding(28)
        .onAppear { model.ensure() }
        .onChange(of: model.filter) { _ in model.scrollOffset = 0 }
        .onChange(of: model.query) { _ in model.scrollOffset = 0 }
        .onDisappear { model.dismissReview(); confirmTrash = nil }
        .alert("Cleanup couldn’t finish", isPresented: Binding(get: { model.error != nil && model.recovery == nil }, set: { if !$0 { model.error = nil } })) { Button("OK") { model.error = nil } } message: { Text(model.error ?? "") }
        .sheet(isPresented: Binding(get: { model.plan != nil }, set: { if !$0 { model.cancelPlan() } })) { planSheet }
        .sheet(isPresented: Binding(get: { model.recovery != nil }, set: { if !$0 { model.recovery = nil } })) { recoverySheet }
    }

    private func receiptView(_ receipt: EngineReceipt) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(receipt.interrupted ? "Review the interrupted operation" : "Moved to Recovery",
                  systemImage: receipt.interrupted ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.title2.weight(.semibold))
                .foregroundStyle(receipt.interrupted ? Color.orange : Color.primary)
            Text("Open Recovery to check each item, restore it, or move eligible items to Trash. Recovery still uses disk space.")
                .font(.callout).foregroundStyle(.secondary)
            List(receipt.items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(abbreviatedPath(item.original)).lineLimit(1).truncationMode(.middle).help(item.original)
                    Text(item.detail).font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }.listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.08)))
            HStack {
                Button("Open Recovery") { model.showRecovery() }.disabled(model.busy != nil)
                Spacer()
                Button("Scan Again") { model.rescan() }.buttonStyle(.borderedProminent).disabled(model.busy != nil)
            }
        }
    }

    private var planSheet: some View {
        let plan = model.plan ?? []
        return VStack(alignment: .leading, spacing: 16) {
            Label("Move \(plural(plan.count, "cache")) to Recovery?", systemImage: "clock.arrow.circlepath")
                .font(.title2.weight(.semibold))
            Text("Diskey rechecks activity and file changes before each move. You can restore these items or move them to Trash afterward. This step doesn’t free disk space yet.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(plan) { candidate in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(abbreviatedPath(candidate.path)).lineLimit(1).truncationMode(.middle).help(candidate.path)
                        Text(candidate.consequences).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(formattedBytes(candidate.measurement.logicalBytes)).monospacedDigit().foregroundStyle(.secondary)
                }.padding(.vertical, 3)
            }.listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
            HStack {
                Text("Total \(formattedBytes(totalBytes(plan.map(\.measurement.logicalBytes))))").font(.headline).monospacedDigit()
                Spacer()
                Button("Cancel", action: model.cancelPlan).keyboardShortcut(.cancelAction)
                Button("Move to Recovery", action: model.quarantine)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(model.busy != nil)
            }
        }.padding(24).frame(width: 650, height: 460)
    }

    private var recoverySheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Cleanup Recovery", systemImage: "clock.arrow.circlepath").font(.title2.weight(.semibold))
                Spacer()
                Button("Refresh", action: model.showRecovery).disabled(model.busy != nil)
                Button("Done") { model.recovery = nil }.keyboardShortcut(.cancelAction)
            }
            Text("Restore never replaces an existing file. Items in Trash can only be restored while they still exist there. Moving an item to Trash doesn’t permanently delete it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let busy = model.busy { HStack { ProgressView().controlSize(.small); Text(busy).font(.callout).foregroundStyle(.secondary) } }
            if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            if model.recovery?.isEmpty == true {
                QuietState(symbol: "clock.arrow.circlepath", title: "No recovery items", detail: "Caches moved to Recovery will appear here so you can restore them or move them to Trash.")
            } else {
                List(model.recovery ?? []) { item in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(abbreviatedPath(item.original)).lineLimit(1).truncationMode(.middle).help(item.original)
                            Text("\(item.state.replacingOccurrences(of: "_", with: " ").capitalized) · \(item.detail)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(item.stored)]) } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }.buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show \(item.original) in Finder")
                        if item.canRestore { Button("Restore") { model.restore(item.id) }.disabled(model.busy != nil) }
                        if item.state == "quarantined" { Button("Move to Trash…") { confirmTrash = item }.disabled(model.busy != nil) }
                    }.padding(.vertical, 4)
                }.listStyle(.inset)
            }
        }.padding(24).frame(width: 720, height: 480)
        .alert("Move this recovery item to macOS Trash?", isPresented: Binding(get: { confirmTrash != nil }, set: { if !$0 { confirmTrash = nil } })) {
            Button("Cancel", role: .cancel) { confirmTrash = nil }
            Button("Move to Trash", role: .destructive) { if let item = confirmTrash { model.trash(item.id) }; confirmTrash = nil }
        } message: { Text(confirmTrash?.original ?? "") }
    }

    private func filtered(_ report: EngineReport) -> [EngineCandidate] {
        report.candidates.filter { item in
            (model.filter == "all" || (model.filter == "leftovers" ? item.kind == "possible_app_leftover" : item.kind == "recognized_cache")) &&
            (model.query.isEmpty || item.path.localizedCaseInsensitiveContains(model.query) || item.explanation.localizedCaseInsensitiveContains(model.query))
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
            Picker("Show", selection: $model.filter) {
                Text("All Items").tag("all")
                Text("Caches").tag("caches")
                Text("Leftovers").tag("leftovers")
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 310)
            let selectable = Set(filtered(report).filter(\.canQuarantine).map(\.id))
            let allSelected = !selectable.isEmpty && selectable.isSubset(of: model.selected)
            Button(allSelected ? "Deselect All" : "Select All") {
                if allSelected { model.selected.subtract(selectable) } else { model.selected.formUnion(selectable) }
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(selectable.isEmpty || !model.canSelect)
            .help("Selects every item in this list that can be cleaned. Items marked “Review only” stay unselected.")
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter results", text: $model.query).textFieldStyle(.plain)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless).accessibilityLabel("Clear filter")
                }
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
                        List(visible, selection: $model.focused) { candidate in
                            candidateRow(candidate, report: report).tag(candidate.id)
                        }.listStyle(.inset).frame(minWidth: 300)
                        .background(RememberScroll(offset: Binding(get: { model.scrollOffset }, set: { model.scrollOffset = $0 })))
                    }
                    Divider()
                    ScrollView {
                        if let candidate = report.candidates.first(where: { $0.id == model.focused }) {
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
                Text(model.selected.isEmpty ? "Nothing selected" : "\(plural(model.selected.count, "item")) selected · \(formattedBytes(model.selectedBytes))")
                    .fontWeight(.medium).monospacedDigit()
                let hidden = model.selected.subtracting(Set(visible.map(\.id))).count
                Text(hidden > 0 ? "\(plural(hidden, "selected item")) hidden by your filters." : "File sizes aren’t guaranteed recovered space.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !model.selected.isEmpty {
                Button("Clear") { model.selected = [] }.disabled(model.busy != nil)
            }
            Button("Review Selected…", action: model.prepare)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.selected.isEmpty || !model.canSelect)
        }
    }

    private func candidateRow(_ candidate: EngineCandidate, report: EngineReport) -> some View {
        HStack(spacing: 10) {
            Toggle("Select \(candidate.path)", isOn: Binding(
                get: { model.selected.contains(candidate.id) },
                set: { if $0 { model.selected.insert(candidate.id) } else { model.selected.remove(candidate.id) } }
            ))
            .toggleStyle(.checkbox).labelsHidden()
            .disabled(!candidate.canQuarantine || !model.canSelect)
            Image(systemName: candidate.kind == "possible_app_leftover" ? "app.dashed" : "folder")
                .foregroundStyle(Color.accentColor).font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(candidate.headline).fontWeight(.medium).lineLimit(1)
                Text(abbreviatedPath(candidate.path))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text(status(candidate)).font(.caption).foregroundStyle(candidate.canQuarantine ? Color.green : Color.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(formattedBytes(candidate.measurement.logicalBytes)).font(.callout).monospacedDigit()
        }.padding(.vertical, 7).help(candidate.path)
    }

    private func candidateDetails(_ candidate: EngineCandidate) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: candidate.kind == "possible_app_leftover" ? "app.dashed" : "folder")
                .font(.system(size: 32, weight: .light)).foregroundStyle(Color.accentColor)
            Text(candidate.headline).font(.title3.weight(.semibold)).textSelection(.enabled)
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
            LabeledContent("File size", value: formattedBytes(candidate.measurement.logicalBytes))
            LabeledContent("On disk", value: formattedBytes(candidate.measurement.allocatedBytes))
            if !candidate.measurement.complete {
                Label("Measurement incomplete", systemImage: "exclamationmark.triangle").font(.caption)
            }
            Text(candidate.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: candidate.path)]) }
            if candidate.canQuarantine {
                Toggle("Include in cleanup", isOn: Binding(
                    get: { model.selected.contains(candidate.id) },
                    set: { if $0 { model.selected.insert(candidate.id) } else { model.selected.remove(candidate.id) } }
                )).toggleStyle(.checkbox).disabled(!model.canSelect)
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ candidate: EngineCandidate) -> String {
        if candidate.kind == "possible_app_leftover" { return "Possible leftover · review only" }
        if candidate.activity == "running" { return "App is running · review only" }
        if candidate.activity == "unknown" { return "Activity not verified · review only" }
        if !candidate.canQuarantine { return "Review only" }
        return "Rebuildable cache"
    }
}
