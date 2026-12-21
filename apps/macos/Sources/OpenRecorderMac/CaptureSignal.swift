import Foundation

/// Only the producer completes a shared signal. A caller can stop waiting
/// without cancelling the writer or consuming the result for other callers.
final class CaptureSignal<Value: Sendable>: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Value, Error>
        let timer: Task<Void, Never>
    }

    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [UUID: Waiter] = [:]
    private let operationDeadline: Bool

    init(operationDeadline: Bool = false) {
        self.operationDeadline = operationDeadline
    }

    /// Keep the completion-handler API for operations that can fail to
    /// call back. Their async overloads have no timeout.
    static func begin(_ operation: (@escaping @Sendable (Error?) -> Void) -> Void) -> CaptureSignal<Void> where Value == Void {
        // Stream start/stop each has one owner and a terminal deadline.
        let signal = CaptureSignal<Void>(operationDeadline: true)
        operation { error in
            signal.resolve(error.map { .failure($0) } ?? .success(()))
        }
        return signal
    }

    var succeeded: Bool {
        lock.withLock {
            if case .success = result { return true }
            return false
        }
    }

    func resolve(_ outcome: Result<Value, Error>) {
        let pending: [Waiter] = lock.withLock {
            guard result == nil else { return [] }
            result = outcome
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in pending {
            waiter.timer.cancel()
            waiter.continuation.resume(with: outcome)
        }
    }

    private func stopWaiting(_ id: UUID, error: Error) {
        let waiter = lock.withLock { waiters.removeValue(forKey: id) }
        waiter?.timer.cancel()
        waiter?.continuation.resume(throwing: error)
    }

    func wait(timeout: Duration, failure: Error) async throws -> Value {
        if let ready = lock.withLock({ result }) { return try ready.get() }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready: Result<Value, Error>? = lock.withLock {
                    // Cancellation can run before this continuation is installed.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if let result { return result }
                    let timer = Task<Void, Never> {
                        do { try await Task.sleep(for: timeout) } catch { return }
                        if operationDeadline {
                            resolve(.failure(failure))
                        } else {
                            stopWaiting(id, error: failure)
                        }
                    }
                    waiters[id] = Waiter(continuation: continuation, timer: timer)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            self.stopWaiting(id, error: CancellationError())
        }
    }
}
