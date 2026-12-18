import Foundation
import Combine

@MainActor
final class ScanCoordinator {
    private var occupied = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    func run<T>(_ operation: () async throws -> T) async throws -> T {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if occupied {
                try await withCheckedThrowingContinuation { waiters.append((id, $0)) }
            } else {
                occupied = true
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.waiters.firstIndex(where: { $0.0 == id }) {
                    self.waiters.remove(at: index).1.resume(throwing: CancellationError())
                }
            }
        }
        defer {
            if waiters.isEmpty { occupied = false }
            else { waiters.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

@MainActor
class RetainedScan<Scope: Equatable, Value>: ObservableObject {
    typealias Operation = (Scope, @escaping @Sendable (String) -> Void) async throws -> Value
    @Published private(set) var value: Value?
    @Published private(set) var scope: Scope?
    @Published private(set) var scanning = false
    @Published private(set) var progress = ""
    @Published private(set) var error: String?
    @Published private(set) var scannedAt: Date?
    @Published private(set) var cancelled = false
    @Published private(set) var stale = false
    private var attempted = false
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private let coordinator: ScanCoordinator
    private let operation: Operation
    var didFinish: ((Value) -> Void)?
    var willStart: ((_ scopeChanged: Bool) -> Void)?
    var didStore: ((Scope, Value, Date) -> Void)?

    init(coordinator: ScanCoordinator, operation: @escaping Operation) {
        self.coordinator = coordinator
        self.operation = operation
    }

    func ensure(_ scope: Scope) {
        guard self.scope != scope || !attempted else { return }
        refresh(scope)
    }

    func refresh(_ scope: Scope) {
        cancel()
        willStart?(self.scope != scope)
        if self.scope != scope { value = nil; scannedAt = nil }
        self.scope = scope
        attempted = true
        run(scope, waiting: "Waiting for other scans…") { [operation] progress in try await operation(scope, progress) }
    }

    // Replaces the retained value with a cheaper partial rescan. A failure keeps the value it started from.
    func update(_ change: @escaping (Value, @escaping @Sendable (String) -> Void) async throws -> Value) {
        guard let scope, let value, !scanning else { return }
        run(scope, waiting: "Updating changed folders…") { progress in try await change(value, progress) }
    }

    // Shows a result saved by an earlier launch. It is only a starting point for the next scan.
    @discardableResult
    func restore(scope: Scope, value: Value, scannedAt: Date, stale: Bool, attempted: Bool) -> Bool {
        guard self.scope == nil, !self.attempted, !scanning else { return false }
        self.scope = scope
        self.value = value
        self.scannedAt = scannedAt
        self.stale = stale
        self.attempted = attempted
        return true
    }

    private func run(_ scope: Scope, waiting: String, job: @escaping (@escaping @Sendable (String) -> Void) async throws -> Value) {
        cancelled = false
        stale = value != nil
        error = nil
        scanning = true
        progress = waiting
        let generation = UUID()
        self.generation = generation
        task = Task { [weak self, coordinator] in
            do {
                let result = try await coordinator.run {
                    try await job { [weak self] message in
                        Task { @MainActor [weak self] in
                            guard self?.generation == generation else { return }
                            self?.progress = message
                        }
                    }
                }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                let date = Date()
                self.value = result
                self.scannedAt = date
                self.stale = false
                self.scanning = false
                self.task = nil
                self.didFinish?(result)
                self.didStore?(scope, result, date)
            } catch {
                guard let self, self.generation == generation else { return }
                self.scanning = false
                self.task = nil
                if error is CancellationError { self.cancelled = true }
                else { self.error = error.localizedDescription }
            }
        }
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        if scanning { cancelled = true }
        scanning = false
    }

    func invalidate(discard: Bool = false) {
        cancel()
        stale = true
        if discard { value = nil; scannedAt = nil }
    }

    func markStale() {
        if value != nil { stale = true }
    }

    // Keeps the current value on screen and rescans the next time the tool asks for this scope.
    func refreshOnReturn() {
        cancel()
        cancelled = false
        stale = value != nil
        attempted = false
    }
}

func detachedScan<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .utility, operation: operation)
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: { worker.cancel() }
}
