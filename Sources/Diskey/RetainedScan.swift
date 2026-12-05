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
        if self.scope != scope { value = nil; scannedAt = nil }
        self.scope = scope
        attempted = true
        cancelled = false
        stale = value != nil
        error = nil
        scanning = true
        progress = "Waiting for other scans…"
        let generation = UUID()
        self.generation = generation
        task = Task { [weak self, coordinator, operation] in
            do {
                let result = try await coordinator.run {
                    try await operation(scope) { [weak self] message in
                        Task { @MainActor [weak self] in
                            guard self?.generation == generation else { return }
                            self?.progress = message
                        }
                    }
                }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.value = result
                self.scannedAt = Date()
                self.stale = false
                self.scanning = false
                self.task = nil
                self.didFinish?(result)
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
}

func detachedScan<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .utility, operation: operation)
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: { worker.cancel() }
}
