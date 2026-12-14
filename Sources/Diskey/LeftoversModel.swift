import AppKit
import DiskeyCore
import SwiftUI

@MainActor
final class LeftoversModel: ObservableObject {
    @Published private(set) var report: EngineLeftoverReport?
    @Published private(set) var scannedAt: Date?
    @Published private(set) var busy: String?
    @Published private(set) var stale = false
    @Published var error: String?
    @Published var selected = Set<String>()
    @Published var plan: [EngineUninstallCandidate]?
    @Published var receipt: EngineUninstallReceipt?
    var didMutate: (([String]) -> Void)?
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

    var removable: [EngineLeftoverGroup] { report?.groups.filter { !$0.removable.isEmpty } ?? [] }
    var kept: [EngineLeftoverGroup] { report?.groups.filter { $0.removable.isEmpty } ?? [] }
    var removableBytes: UInt64 { totalBytes(removable.map(\.removableBytes)) }
    var selectedGroups: [EngineLeftoverGroup] { removable.filter { selected.contains($0.id) } }
    var selectedBytes: UInt64 { totalBytes(selectedGroups.map(\.removableBytes)) }
    var canCancel: Bool { busy != nil && !mutating }
    var canReview: Bool { busy == nil && !stale && !selectedGroups.isEmpty }

    func ensure() {
        if !attempted || (stale && busy == nil && receipt == nil && plan == nil) { scan() }
    }

    func scan() {
        guard busy == nil else { return }
        stop()
        attempted = true
        plan = nil; receipt = nil; selected = []
        let client = makeClient()
        self.client = client
        perform("Looking for files left by removed apps…") {
            _ = try await client.startUninstaller()
            try Task.checkCancellation()
            let response = try await client.send(.leftovers)
            try Task.checkCancellation()
            guard let report = response.leftoverReport else { throw self.invalidResponse() }
            self.report = report
            self.scannedAt = Date()
            self.stale = false
        }
    }

    func toggle(_ group: EngineLeftoverGroup) {
        guard !group.removable.isEmpty else { return }
        if !selected.insert(group.id).inserted { selected.remove(group.id) }
    }

    func toggleAll() {
        selected = selectedGroups.count == removable.count ? [] : Set(removable.map(\.id))
    }

    func prepare() {
        guard canReview, let client else { return }
        let paths = selectedGroups.flatMap { $0.removable.map(\.path) }
        let review = UUID()
        reviewGeneration = review
        perform("Checking that nothing still uses these files…") {
            let response = try await client.send(.prepareLeftovers(paths))
            try Task.checkCancellation()
            guard self.reviewGeneration == review else { _ = try await client.send(.cancelPlan); return }
            guard let candidates = response.uninstallCandidates, candidates.count == paths.count else { throw self.invalidResponse() }
            self.plan = candidates
        }
    }

    func remove() {
        guard busy == nil, plan != nil, let client else { return }
        plan = nil
        perform("Moving leftovers to Recovery…", mutation: true) {
            let response = try await client.send(.removeLeftovers)
            try Task.checkCancellation()
            guard let receipt = response.uninstallReceipt else { throw self.invalidResponse() }
            self.receipt = receipt
            self.report = nil; self.selected = []; self.stale = true
            self.didMutate?(receipt.records.filter { $0.state == "removed" }.map(\.original))
        }
    }

    func recover(trash: Bool) {
        guard busy == nil, let client, let records = receipt?.records else { return }
        let items = records.filter { trash ? $0.canTrash : $0.canRestore }
        guard !items.isEmpty else { return }
        perform(trash ? "Moving leftovers to the Trash…" : "Putting files back…", mutation: true) {
            var updated: [String: EngineUninstallRecord] = [:]
            var failure: Error?
            for item in items {
                do {
                    let response = try await client.send(trash ? .trash(item.id) : .restore(item.id))
                    guard let record = response.uninstallRecord, record.id == item.id else { throw self.invalidResponse() }
                    updated[item.id] = record
                } catch { failure = error; break }
            }
            self.receipt = EngineUninstallReceipt(records: records.map { updated[$0.id] ?? $0 }, preserved: nil, interrupted: failure != nil)
            self.didMutate?(updated.values.map(\.original))
            if let failure { throw failure }
        }
    }

    func finish() {
        receipt = nil
        scan()
    }

    func dismissReview() {
        reviewGeneration = UUID()
        let hadPlan = plan != nil
        plan = nil
        if hadPlan, busy == nil, let client {
            perform("Discarding removal plan…") { _ = try await client.send(.cancelPlan) }
        }
    }

    func filesChanged(_ paths: [String]) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let relevant = paths.isEmpty || paths.contains { path in
            PathScope.overlaps(home + "/Library", path) || path.split(separator: "/").contains { $0.lowercased().hasSuffix(".app") }
        }
        if relevant { invalidate() }
    }

    func invalidate() {
        guard attempted, receipt == nil else { return }
        if busy != nil && !mutating { stop(); attempted = false }
        stale = true; selected = []
        dismissReview()
    }

    func cancel() {
        guard canCancel else { return }
        stop(); stale = true; selected = []
        error = "Search cancelled. Scan again when you’re ready."
    }

    func stop() {
        generation = UUID(); reviewGeneration = UUID()
        task?.cancel(); task = nil; client?.stop(); client = nil; busy = nil; plan = nil; mutating = false
    }

    private func invalidResponse() -> Error { NSError(domain: "Diskey", code: 1, userInfo: [NSLocalizedDescriptionKey: "The engine returned an incomplete response. Scan again."]) }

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
            }
            guard self.generation == current else { return }
            self.busy = nil
            self.mutating = false
        }
    }
}
