import Foundation

/// Coalesces updates and runs them after synchronous property setters finish.
@MainActor
final class KnotBarUpdateScheduler {
    private var pendingUpdate: DispatchWorkItem?

    func schedule(after delay: TimeInterval = 0, _ update: @escaping () -> Void) {
        guard pendingUpdate == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingUpdate = nil
            update()
        }
        pendingUpdate = work
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func cancel() {
        pendingUpdate?.cancel()
        pendingUpdate = nil
    }
}
