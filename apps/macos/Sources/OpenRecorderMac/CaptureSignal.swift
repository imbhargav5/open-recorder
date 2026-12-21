import Foundation

/// A one-shot ScreenCaptureKit callback can arrive before, during or after
/// waiter registration. Resolve once, including on timeout or cancellation.
final class CaptureSignal<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [CheckedContinuation<Value, Error>] = []

    /// Keep the completion-handler API for operations that can fail to
    /// call back. Their async overloads have no timeout.
    static func begin(_ operation: (@escaping @Sendable (Error?) -> Void) -> Void) -> CaptureSignal<Void> where Value == Void {
        let signal = CaptureSignal<Void>()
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
        let pending: [CheckedContinuation<Value, Error>] = lock.withLock {
            guard result == nil else { return [] }
            result = outcome
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume(with: outcome) }
    }

    func wait(timeout: Duration, failure: Error) async throws -> Value {
        if let ready = lock.withLock({ result }) { return try ready.get() }
        let timer = Task {
            try await Task.sleep(for: timeout)
            resolve(.failure(failure))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock {
                    if result == nil { waiters.append(continuation) }
                    return result
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            self.resolve(.failure(CancellationError()))
        }
    }
}
