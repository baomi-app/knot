import Foundation
import XCTest

@MainActor
final class KnotBarAssessmentSessionTests: XCTestCase {
    private func policy(
        visible: Set<String> = ["visible"], hidden: Set<String> = ["hidden"]
    ) -> KnotBarVisibilityPolicy {
        KnotBarVisibilityPolicy(
            runningBundleIdentifiers: visible.union(hidden),
            hidden: hidden,
            ownBundleIdentifier: "app.baomi.knot"
        )
    }

    private final class Token {
        let allowed: Set<String>
        let completion: KnotBarAssessmentSession.Completion
        var invalidations = 0

        init(allowed: Set<String>, completion: @escaping KnotBarAssessmentSession.Completion) {
            self.allowed = allowed
            self.completion = completion
        }
    }

    @MainActor
    private final class Fixture {
        let settlingDelay: Duration
        let activationTimeout: Duration
        init(settlingDelay: Duration = .zero, activationTimeout: Duration = .seconds(5)) {
            self.settlingDelay = settlingDelay
            self.activationTimeout = activationTimeout
        }

        var tokens: [Token] = []
        var failures: [String] = []
        var commits = 0
        lazy var session = KnotBarAssessmentSession(
            settlingDelay: settlingDelay,
            activationTimeout: activationTimeout,
            activate: { [unowned self] allowed, completion in
                let token = Token(allowed: allowed, completion: completion)
                tokens.append(token)
                return token
            },
            invalidate: { ($0 as? Token)?.invalidations += 1 },
            onApplied: { [unowned self] in commits += 1 },
            onFailure: { [unowned self] in failures.append($0) }
        )
    }

    func testChangesDuringAnimationCoalesceAndRevealCancelsQueuedRefresh() async throws {
        let f = Fixture(settlingDelay: .milliseconds(25))
        f.session.apply(policy())
        XCTAssertTrue(f.session.isTransitioning)
        let firstRevision = f.session.layoutRevision
        f.tokens.first?.completion(nil)
        XCTAssertNotEqual(firstRevision, f.session.layoutRevision)
        XCTAssertTrue(f.session.isTransitioning)
        for index in 0..<20 { f.session.apply(policy(visible: ["app-\(index)"])) }
        XCTAssertEqual(f.tokens.count, 1)
        for _ in 0..<100 where f.tokens.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(f.tokens.count, 2)
        XCTAssertEqual(f.tokens.last?.allowed, policy(visible: ["app-19"]).allowed)
        f.tokens.last?.completion(nil)
        f.session.apply(policy(visible: ["queued"]))
        f.session.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(f.session.isTransitioning)
        XCTAssertEqual(f.tokens.map(\.invalidations), [1, 1])
        XCTAssertEqual(f.commits, 0)
        XCTAssertNil(f.session.policy)
    }

    func testRapidHideAfterRevealWaitsForIconsToSettle() async throws {
        let f = Fixture(settlingDelay: .milliseconds(25))
        f.session.apply(policy())
        f.tokens.first?.completion(nil)
        f.session.stop()
        f.session.apply(policy(visible: ["last"]))
        XCTAssertEqual(f.tokens.count, 1)
        for _ in 0..<100 where f.tokens.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(f.tokens.count, 2)
        f.tokens.last?.completion(nil)
        for _ in 0..<100 where f.session.isTransitioning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(f.commits, 1)
        XCTAssertEqual(f.session.policy, policy(visible: ["last"]))
        f.session.stop()
    }

    func testReversingAnAcknowledgedHideWaitsForTheCurrentAnimation() async throws {
        let f = Fixture(settlingDelay: .milliseconds(25))
        f.session.apply(policy())
        let token = try XCTUnwrap(f.tokens.first)
        token.completion(nil)
        f.session.reveal()
        XCTAssertEqual(token.invalidations, 0)
        for _ in 0..<100 where f.session.isTransitioning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(token.invalidations, 1)
        XCTAssertEqual(f.commits, 0)
        XCTAssertNil(f.session.policy)
    }

    func testChangingMindDuringTheSameAnimationDoesNotMoveIconsTwice() async throws {
        let f = Fixture(settlingDelay: .milliseconds(25))
        f.session.apply(policy())
        let token = try XCTUnwrap(f.tokens.first)
        token.completion(nil)
        f.session.reveal()
        f.session.cancelPendingReveal()
        for _ in 0..<100 where f.session.isTransitioning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(token.invalidations, 0)
        XCTAssertEqual(f.commits, 1)
        XCTAssertEqual(f.tokens.count, 1)
        f.session.stop()
        XCTAssertEqual(token.invalidations, 1)
    }

    func testTimeoutFailsOpenAndLateSuccessIsIgnored() async throws {
        let f = Fixture(activationTimeout: .milliseconds(20))
        f.session.apply(policy())
        for _ in 0..<100 where f.failures.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        f.tokens.first?.completion(nil)
        XCTAssertEqual(f.failures.count, 1)
        XCTAssertEqual(f.tokens.first?.invalidations, 1)
        XCTAssertNil(f.session.policy)
        XCTAssertEqual(f.commits, 0)
    }

    func testReplacementPreservesOldAssertionUntilNewOneIsReady() async throws {
        let f = Fixture()
        f.session.apply(policy())
        let first = try XCTUnwrap(f.tokens.first)
        XCTAssertEqual(f.commits, 0)
        first.completion(nil)
        f.session.apply(policy(visible: ["visible", "new"]))
        XCTAssertEqual(f.tokens.count, 2)
        XCTAssertEqual(first.invalidations, 0)
        XCTAssertEqual(f.commits, 1)
        f.tokens.last?.completion(nil)
        XCTAssertEqual(first.invalidations, 1)
        XCTAssertEqual(f.tokens.last?.invalidations, 0)
        XCTAssertEqual(f.commits, 2)
        f.session.stop()
    }

    func testRepeatedRefreshAndTerminatingAppsDoNotAnimateTheBar() async {
        let f = Fixture()
        f.session.apply(policy(visible: ["visible", "transient"]))
        f.tokens.first?.completion(nil)
        for _ in 0..<10 { f.session.apply(policy()) }
        f.session.apply(policy(visible: ["visible", "transient"]))
        XCTAssertEqual(f.tokens.count, 1)
        XCTAssertEqual(f.tokens.first?.invalidations, 0)
        // Explicitly moving an allowed item into the hidden set must still apply.
        f.session.apply(policy(hidden: ["hidden", "transient"]))
        XCTAssertEqual(f.tokens.count, 2)
        f.session.stop()
    }

    func testLaunchBurstWhilePendingAppliesOnlyTheLatestPlacement() async {
        let f = Fixture()
        f.session.apply(policy())
        f.session.apply(policy(visible: ["visible", "one"]))
        f.session.apply(policy(visible: ["visible", "two"]))
        let latest = policy(visible: ["visible", "three"], hidden: ["hidden", "one"])
        f.session.apply(latest)
        XCTAssertEqual(f.tokens.count, 1)
        f.tokens.first?.completion(nil)
        XCTAssertEqual(f.tokens.count, 2)
        XCTAssertEqual(f.tokens.last?.allowed, latest.allowed)
        XCTAssertEqual(f.commits, 0)
        f.tokens.last?.completion(nil)
        XCTAssertEqual(f.commits, 1)
        f.session.stop()
    }

    func testRevealDuringReplacementDiscardsLateSuccessAndFailure() async throws {
        let f = Fixture()
        f.session.apply(policy())
        f.tokens.first?.completion(nil)
        f.session.apply(policy(visible: ["next"]))
        let pending = try XCTUnwrap(f.tokens.last)
        f.session.stop()
        XCTAssertNil(f.session.policy)
        XCTAssertEqual(f.tokens.map(\.invalidations), [1, 1])
        f.session.apply(policy(visible: ["latest"]))
        pending.completion(nil)
        pending.completion(CancellationError())
        XCTAssertEqual(f.tokens.map(\.invalidations), [1, 1, 0])
        XCTAssertTrue(f.failures.isEmpty)
        XCTAssertEqual(f.commits, 1)
        f.tokens.last?.completion(nil)
        XCTAssertEqual(f.commits, 2)
        f.session.stop()
    }

    func testActivationFailureReleasesBothAssertionsAndAllowsRetry() async {
        let f = Fixture()
        f.session.apply(policy())
        f.tokens.first?.completion(nil)
        f.session.apply(policy(visible: ["latest"]))
        f.tokens.last?.completion(CancellationError())
        XCTAssertNil(f.session.policy)
        XCTAssertEqual(f.failures.count, 1)
        XCTAssertEqual(f.tokens.map(\.invalidations), [1, 1])
        f.session.apply(policy(hidden: []))
        XCTAssertEqual(f.commits, 2)
        XCTAssertEqual(f.tokens.count, 2)
    }

    func testManualRevealCancelsDelayedCollapseAndDoesNotCancelNextTimer() async throws {
        let scheduler = KnotBarUpdateScheduler()
        var calls = 0
        scheduler.schedule(after: 0.015) { calls += 1 }
        scheduler.cancel()
        scheduler.schedule(after: 0.025) { calls += 10 }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(calls, 10)
    }

    func testInitialReadRetriesMissingMenuBarBeforeReportingAFailure() async throws {
        let expected = policy()
        var reads = 0
        var results: [KnotBarVisibilityPolicy?] = []
        let monitor = KnotBarMenuBarMonitor(
            timing: .init(debounce: 0, retries: [], fallback: 60, initialRetries: 2),
            read: { reads += 1; return reads == 3 ? expected : nil },
            onRead: { results.append($0) }
        )
        monitor.start()
        defer { monitor.stop() }
        for _ in 0..<100 where results.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(results, [expected])
    }

    func testMissingMenuBarRetriesAreBounded() async throws {
        var reads = 0
        var results: [KnotBarVisibilityPolicy?] = []
        let monitor = KnotBarMenuBarMonitor(
            timing: .init(debounce: 0, retries: [], fallback: 60, initialRetries: 2),
            read: { reads += 1; return nil },
            onRead: { results.append($0) }
        )
        monitor.start()
        defer { monitor.stop() }
        for _ in 0..<100 where results.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(results, [nil])
    }
}
