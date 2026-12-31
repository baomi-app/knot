import XCTest

@MainActor
final class CaptureFrameBatchTests: XCTestCase {
    private typealias Batch = CaptureFrameBatch<String>
    private enum StreamError: Error { case stopped, failedToStart }

    func testRequiresExactlyTheRequestedDisplaysAndKeepsFirstFrame() async throws {
        let frames = try await Batch.collect(displays: [1, 2]) { frame, _ in
            frame(2, "second display")
            frame(2, "duplicate")
            frame(3, "disconnected display")
            frame(1, "first display")
        } onFailure: {
            XCTFail("Successful capture was torn down")
        }
        XCTAssertEqual(frames, [1: "first display", 2: "second display"])
    }

    func testStartupFailureAfterEarlyFramesStillCleansUp() async throws {
        var cleanups = 0
        do {
            _ = try await Batch.collect(displays: [1, 2]) { frame, _ in
                frame(1, "first")
                frame(2, "second")
                await Task.yield()
                throw StreamError.failedToStart
            } onFailure: { cleanups += 1 }
            XCTFail("Frames cannot complete the capture while startup is pending")
        } catch StreamError.failedToStart {}
        XCTAssertEqual(cleanups, 1)
    }

    func testStoppedStreamFailsTheWholeBatchOnce() async throws {
        var cleanups = 0
        do {
            _ = try await Batch.collect(displays: [1, 2]) { frame, fail in
                frame(1, "first")
                fail(StreamError.stopped)
                frame(2, "too late")
                fail(StreamError.stopped)
            } onFailure: { cleanups += 1 }
            XCTFail("Unexpected success after stream stopped")
        } catch StreamError.stopped {}
        XCTAssertEqual(cleanups, 1)
    }

    func testMissingDisplayTimesOutAndLateCallbackCannotPoisonRetry() async throws {
        var lateFrame: Batch.OnFrame?
        var cleanups = 0
        do {
            _ = try await Batch.collect(displays: [1, 2], timeout: .milliseconds(30)) { frame, _ in
                lateFrame = frame
                frame(1, "first")
            } onFailure: { cleanups += 1 }
            XCTFail("Missing display must time out")
        } catch Batch.Failure.timedOut {}
        XCTAssertEqual(cleanups, 1)
        let frames = try await Batch.collect(displays: [2]) { frame, _ in
            lateFrame?(2, "first attempt")
            frame(2, "retry")
        } onFailure: { cleanups += 1 }
        XCTAssertEqual(frames, [2: "retry"])
        XCTAssertEqual(cleanups, 1)
    }

    func testTimeoutIncludesSuspendedStartup() async throws {
        var cleanups = 0
        do {
            _ = try await Batch.collect(displays: [1], timeout: .milliseconds(30)) { frame, _ in
                frame(1, "early")
                try await Task.sleep(for: .seconds(5))
            } onFailure: { cleanups += 1 }
            XCTFail("Startup cannot block the deadline")
        } catch Batch.Failure.timedOut {}
        XCTAssertEqual(cleanups, 1)
    }

    func testCancellationCleansUpAnIncompleteBatch() async throws {
        var cleanups = 0
        let task = Task {
            try await Batch.collect(displays: [1, 2]) { frame, _ in
                frame(1, "first")
            } onFailure: { cleanups += 1 }
        }
        await Task.yield()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled capture returned a frame")
        } catch is CancellationError {}
        XCTAssertEqual(cleanups, 1)
    }

    func testEmptyDisplayListDoesNotStartStreams() async throws {
        var cleanups = 0
        do {
            _ = try await Batch.collect(displays: []) { _, _ in
                XCTFail("No stream should be started")
            } onFailure: { cleanups += 1 }
            XCTFail("No displays were available")
        } catch Batch.Failure.noDisplays {}
        XCTAssertEqual(cleanups, 1)
    }
}

final class AnnotationOCRStateTests: XCTestCase {
    func testChangingCropClearsCachedText() {
        var state = AnnotationOCRState()
        let id = state.begin()
        XCTAssertTrue(state.finish(id, text: "上一个选区"))
        XCTAssertEqual(state.text, "上一个选区")
        state.invalidate()
        XCTAssertNil(state.text)
        XCTAssertFalse(state.isRecognizing)
    }

    func testStaleCompletionCannotReplaceNewRequestOrResult() {
        var state = AnnotationOCRState()
        let previous = state.begin()
        state.invalidate()
        XCTAssertFalse(state.finish(previous, text: "old"))
        let current = state.begin()
        XCTAssertFalse(state.finish(previous, text: nil))
        XCTAssertTrue(state.isRecognizing)
        XCTAssertTrue(state.finish(current, text: "new"))
        XCTAssertFalse(state.finish(previous, text: "stale"))
        XCTAssertFalse(state.finish(current, text: "duplicate"))
        XCTAssertEqual(state.text, "new")
        XCTAssertFalse(state.isRecognizing)
    }

    func testEmptyResultCanBeRetried() {
        var state = AnnotationOCRState()
        let id = state.begin()
        XCTAssertTrue(state.finish(id, text: "  \n"))
        XCTAssertNil(state.text)
        XCTAssertFalse(state.isRecognizing)
        let retry = state.begin()
        XCTAssertTrue(state.finish(retry, text: "found"))
        XCTAssertEqual(state.text, "found")
    }
}
