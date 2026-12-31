import Foundation

/// Replacing a macOS 27 menu-bar assertion is asynchronous. Leaving a gap
/// between assertions makes the system lay out the entire bar twice.
@MainActor
final class KnotBarAssessmentSession {
    typealias Completion = @MainActor (Error?) -> Void
    typealias Activate = (Set<String>, @escaping Completion) -> AnyObject?

    private struct Assertion {
        let token: AnyObject
        let allowed: Set<String>
    }

    private let activate: Activate
    private let invalidate: (AnyObject) -> Void
    private let onApplied: () -> Void
    private let onFailure: (String) -> Void
    private let settlingDelay: Duration
    private let activationTimeout: Duration
    private var active: Assertion?
    private var pending: (id: UUID, assertion: Assertion)?
    private var timeout: Task<Void, Never>?
    private var settling: Task<Void, Never>?
    private var revealAfterLayout = false
    private(set) var policy: KnotBarVisibilityPolicy?
    private(set) var layoutRevision: UInt64 = 0
    var isTransitioning: Bool { pending != nil || settling != nil }

    init(
        settlingDelay: Duration = .milliseconds(350),
        activationTimeout: Duration = .seconds(5),
        activate: @escaping Activate,
        invalidate: @escaping (AnyObject) -> Void,
        onApplied: @escaping () -> Void,
        onFailure: @escaping (String) -> Void
    ) {
        self.settlingDelay = settlingDelay
        self.activationTimeout = activationTimeout
        self.activate = activate
        self.invalidate = invalidate
        self.onApplied = onApplied
        self.onFailure = onFailure
    }

    func apply(_ policy: KnotBarVisibilityPolicy) {
        // Keep the newest desired placement while one activation is in flight.
        self.policy = policy
        guard !isTransitioning else { return }
        guard !policy.hidden.isEmpty else {
            if let active {
                self.active = nil
                invalidate(active.token)
                waitForLayout()
                return
            }
            onApplied()
            return
        }
        // Exiting apps no longer draw an icon. Removing their IDs from a live
        // allowlist would animate every other item for no visible benefit.
        if let active, policy.allowed.isSubset(of: active.allowed),
           active.allowed.isDisjoint(with: policy.hidden) {
            onApplied()
            return
        }

        layoutRevision &+= 1
        let id = UUID()
        guard let token = activate(policy.allowed, { [weak self] error in
            self?.didActivate(id: id, error: error)
        }) else {
            fail("Knot Bar is not available on this macOS 27 build.")
            return
        }
        pending = (id, Assertion(token: token, allowed: policy.allowed))
        timeout = Task { [weak self, activationTimeout] in
            do { try await Task.sleep(for: activationTimeout) } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.fail("Hiding menu bar items timed out. Try again.")
        }
    }

    /// A click during a confirmed hide should not start the reverse animation
    /// on the same icons. An unconfirmed request can still be cancelled now.
    func reveal() {
        guard active != nil, settling != nil else {
            stop()
            return
        }
        revealAfterLayout = true
    }

    func cancelPendingReveal() {
        revealAfterLayout = false
    }

    func stop() {
        revealAfterLayout = false
        timeout?.cancel()
        timeout = nil
        let oldPending = pending
        let oldActive = active
        pending = nil
        active = nil
        policy = nil
        if let oldPending { invalidate(oldPending.assertion.token) }
        if let oldActive { invalidate(oldActive.token) }
        if oldPending != nil || oldActive != nil { waitForLayout() }
    }

    private func didActivate(id: UUID, error: Error?) {
        guard let pending, pending.id == id else { return }
        if let error {
            fail("Could not hide menu bar items: \(error.localizedDescription)")
            return
        }
        timeout?.cancel()
        timeout = nil
        self.pending = nil
        let previous = active
        active = pending.assertion
        if let previous { invalidate(previous.token) }
        waitForLayout()
    }

    // The system acknowledges the request before the icons finish moving.
    // Keep just the latest policy until both the animation and any reveal
    // that interrupted it have settled.
    private func waitForLayout() {
        layoutRevision &+= 1
        settling?.cancel()
        settling = nil
        guard settlingDelay > .zero else {
            if let policy { apply(policy) }
            return
        }
        settling = Task { [weak self, settlingDelay] in
            do { try await Task.sleep(for: settlingDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.settling = nil
            if self.revealAfterLayout {
                self.stop()
            } else if let policy = self.policy {
                self.apply(policy)
            }
        }
    }

    private func fail(_ message: String) {
        stop()
        onFailure(message)
    }
}
