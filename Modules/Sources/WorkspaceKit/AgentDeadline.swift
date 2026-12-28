import Foundation

/// One completion on the main actor. A task group would wait for a stalled
/// reader to acknowledge cancellation before allowing the chat to time out.
/// Operations must be read-only until their result has been validated.
@MainActor final class AgentDeadline<Value> {
  private var started = false
  private var continuation: CheckedContinuation<Value, Error>?
  private var worker: Task<Void, Never>?
  private var timer: Task<Void, Never>?

  func run(for duration: Duration, operation: @MainActor @escaping () async throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    guard duration > .zero else { throw AgentFailure.timeout }
    guard !started else { throw AgentFailure.invalidPlan }
    started = true
    let end = ContinuousClock.now.advanced(by: duration)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { receiver in
        continuation = receiver
        timer = Task { [weak self] in
          do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
          self?.finish(.failure(AgentFailure.timeout))
        }
        worker = Task { [weak self] in
          do {
            try Task.checkCancellation()
            let value = try await operation()
            try Task.checkCancellation()
            guard ContinuousClock.now < end else { throw AgentFailure.timeout }
            self?.finish(.success(value))
          } catch { self?.finish(.failure(error)) }
        }
      }
    } onCancel: {
      Task { @MainActor in self.cancel() }
    }
  }

  func cancel() { finish(.failure(CancellationError())) }

  private func finish(_ result: Result<Value, Error>) {
    guard let receiver = continuation else { return }
    continuation = nil
    timer?.cancel()
    timer = nil
    worker?.cancel()
    worker = nil
    receiver.resume(with: result)
  }
}
