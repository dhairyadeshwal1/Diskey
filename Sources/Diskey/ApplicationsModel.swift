import AppKit
import DiskeyCore
import SwiftUI

@MainActor
protocol UninstallServing: AnyObject {
    func startUninstaller() async throws -> EngineResponse
    func send(_ command: EngineCommand) async throws -> EngineResponse
    func stop()
}
extension EngineClient: UninstallServing {}

@MainActor
final class ApplicationsModel: ObservableObject {
    @Published private(set) var apps: [EngineApplication] = []
    @Published private(set) var issues: [String] = []
    @Published private(set) var report: EngineUninstallReport?
    @Published private(set) var focused: String?
    @Published private(set) var busy: String?
    @Published private(set) var stale = false
    @Published var error: String?
    @Published var query = ""
    @Published var selected = Set<String>()
    @Published var plan: [EngineUninstallCandidate]?
    @Published var receipt: EngineUninstallReceipt?
    @Published var recovery: [EngineUninstallRecord]?
    var didMutate: (([String]) -> Void)?
    var didStore: (([EngineApplication], [String]) -> Void)?
    private var refreshOnReturn = false
    private var cached: [String: EngineUninstallReport] = [:]
    private var client: (any UninstallServing)?
    private var task: Task<Void, Never>?
    private var attempted = false
    private var mutating = false
    private var generation = UUID()
    private var reviewGeneration = UUID()
    private let coordinator: ScanCoordinator
    private let makeClient: () -> any UninstallServing

    init(coordinator: ScanCoordinator, makeClient: (() -> any UninstallServing)? = nil) {
        self.coordinator = coordinator
        self.makeClient = makeClient ?? {
            let directory = Bundle.main.executableURL!.deletingLastPathComponent()
            let home = FileManager.default.homeDirectoryForCurrentUser
            let roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"), home.appendingPathComponent("Applications")].filter { FileManager.default.fileExists(atPath: $0.path) }
            return EngineClient(engine: directory.appendingPathComponent("diskey-engine"), native: directory.appendingPathComponent("DiskeyNativeBridge"), home: home, applicationRoots: roots)
        }
    }

    var filteredApps: [EngineApplication] {
        apps.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.bundleId.localizedCaseInsensitiveContains(query) }
    }
    var canCancel: Bool { busy != nil && !mutating }
    var canReview: Bool {
        busy == nil && !stale && report?.candidates.contains(where: { $0.category == "application" && $0.eligible && selected.contains($0.path) }) == true
    }
    func ensure() {
        if !attempted || (refreshOnReturn && busy == nil && receipt == nil && plan == nil) { refresh() }
    }

    // The saved list is only something to look at while this launch reads the real one.
    @discardableResult
    func restore(apps: [EngineApplication], issues: [String]) -> Bool {
        guard !attempted, self.apps.isEmpty, busy == nil else { return false }
        self.apps = apps
        self.issues = issues
        return true
    }

    func filesChanged(_ paths: [String]) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bundles = paths.filter { path in
            path.split(separator: "/").contains { $0.lowercased().hasSuffix(".app") }
                || ["/Applications", home + "/Applications"].contains { PathScope.contains(path, $0) }
        }
        guard !bundles.isEmpty || paths.contains(where: { PathScope.overlaps(home + "/Library", $0) }) else { return }
        invalidate()
        if !bundles.isEmpty { refreshOnReturn = true }
    }

    func refresh() {
        guard busy == nil else { return }
        stop()
        attempted = true
        refreshOnReturn = false
        cached = [:]; report = nil; focused = nil; selected = []; plan = nil
        let client = makeClient()
        self.client = client
        perform("Reading installed applications…") {
            let response = try await client.startUninstaller()
            try Task.checkCancellation()
            guard let list = response.applications else { throw self.invalidResponse() }
            self.apps = list.apps; self.issues = list.issues; self.stale = false
            self.didStore?(list.apps, list.issues)
        }
    }

    func inspect(_ path: String, refresh: Bool = false) {
        guard busy == nil, let client else { return }
        dismissReview()
        focused = path; report = nil; selected = []; receipt = nil
        if !refresh, !stale, let cached = cached[path] { apply(cached); return }
        perform("Finding files belonging to this app…") {
            let response = try await client.send(.inspectApp(path))
            try Task.checkCancellation()
            guard let report = response.uninstallReport, report.app.path == path else { throw self.invalidResponse() }
            self.cached[path] = report
            self.apply(report)
            self.stale = false
        }
    }

    func prepare() {
        guard canReview, let path = focused, let client else { return }
        let wanted = selected
        let review = UUID()
        reviewGeneration = review
        perform("Checking ownership and preparing removal…") {
            let inspected = try await client.send(.inspectApp(path))
            try Task.checkCancellation()
            guard let fresh = inspected.uninstallReport, fresh.app.path == path else { throw self.invalidResponse() }
            let indices = fresh.candidates.indices.filter { wanted.contains(fresh.candidates[$0].path) && fresh.candidates[$0].eligible }
            guard indices.count == wanted.count else {
                self.apply(fresh)
                throw NSError(domain: "Diskey", code: 1, userInfo: [NSLocalizedDescriptionKey: "Some selected files changed or are now protected. Review the updated results."])
            }
            let response = try await client.send(.prepare(indices))
            try Task.checkCancellation()
            guard self.reviewGeneration == review else { _ = try await client.send(.cancelPlan); return }
            guard let candidates = response.uninstallCandidates, !candidates.isEmpty else { throw self.invalidResponse() }
            self.plan = candidates
        }
    }

    func uninstall() {
        guard busy == nil, plan != nil, let client else { return }
        plan = nil
        perform("Moving the app and selected files to Recovery…", mutation: true) {
            let response = try await client.send(.uninstall)
            try Task.checkCancellation()
            guard let receipt = response.uninstallReceipt else { throw self.invalidResponse() }
            self.receipt = receipt
            let changed = receipt.records.filter { $0.state == "removed" }.map(\.original)
            self.apps.removeAll { changed.contains($0.path) }
            self.didStore?(self.apps, self.issues)
            self.cached = [:]; self.report = nil; self.selected = []; self.focused = nil
            self.didMutate?(changed)
        }
    }

    func showRecovery() {
        guard busy == nil, let client else { return }
        perform("Reading uninstall recovery…") {
            let response = try await client.send(.recovery)
            try Task.checkCancellation()
            guard let records = response.uninstallRecords else { throw self.invalidResponse() }
            self.recovery = records
        }
    }

    func recover(_ records: [EngineUninstallRecord], trash: Bool = false) {
        guard busy == nil, let client else { return }
        let items = records.filter { trash ? $0.canTrash : $0.canRestore }.sorted { !$0.original.hasSuffix(".app") && $1.original.hasSuffix(".app") }
        guard !items.isEmpty else { return }
        perform(trash ? "Moving recovery items to macOS Trash…" : "Restoring files to their original locations…", mutation: true) {
            var changed: [String] = []
            var failure: Error?
            for item in items {
                do {
                    let response = try await client.send(trash ? .trash(item.id) : .restore(item.id))
                    try Task.checkCancellation()
                    guard response.uninstallRecord?.id == item.id, response.uninstallRecord?.state == (trash ? "trashed" : "restored") else { throw self.invalidResponse() }
                    changed.append(item.original)
                } catch { failure = error; break }
            }
            try Task.checkCancellation()
            self.cached = [:]; self.report = nil; self.selected = []; self.focused = nil; self.stale = true
            self.didMutate?(changed)
            let response = try await client.send(.recovery)
            try Task.checkCancellation()
            self.recovery = response.uninstallRecords
            if let failure { throw failure }
        }
    }

    func quitApp() {
        guard busy == nil, let report else { return }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == report.app.path }
        guard !apps.isEmpty else { error = "Quit this app’s background processes, then click Check Again."; return }
        if apps.contains(where: { !$0.terminate() }) { error = "The app could not quit. Save your work and quit it normally, then check again." }
    }

    func dismissReview() {
        reviewGeneration = UUID()
        let hadPlan = plan != nil
        plan = nil
        if hadPlan, busy == nil, let client {
            perform("Discarding removal plan…") { _ = try await client.send(.cancelPlan) }
        }
    }

    func invalidate() {
        if busy != nil && !mutating { stop(); attempted = false }
        cached = [:]; stale = true; selected = []
        dismissReview()
    }

    func cancel() {
        guard canCancel else { return }
        stop(); stale = true; selected = []
        error = "Scan cancelled. Refresh to try again."
    }

    func stop() {
        generation = UUID(); reviewGeneration = UUID()
        task?.cancel(); task = nil; client?.stop(); client = nil; busy = nil; plan = nil; mutating = false
    }

    private func apply(_ report: EngineUninstallReport) {
        self.report = report
        selected = Set(report.candidates.filter { $0.eligible && $0.recommended }.map(\.path))
    }
    private func invalidResponse() -> Error { NSError(domain: "Diskey", code: 1, userInfo: [NSLocalizedDescriptionKey: "The engine returned an incomplete uninstall response. Refresh and try again."]) }
    private func perform(_ message: String, mutation: Bool = false, operation: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        error = nil; busy = message; mutating = mutation
        let current = generation
        task = Task {
            do { try await coordinator.run { try await operation() } }
            catch {
                guard self.generation == current else { return }
                self.error = error.localizedDescription
                self.plan = nil
                if mutation { self.didMutate?([]) }
            }
            guard self.generation == current else { return }
            self.busy = nil
            self.mutating = false
        }
    }
}
