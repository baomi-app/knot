import Foundation

/// Wait for one frame per requested display and for every stream to start.
/// ScreenCaptureKit can deliver a frame before startCapture() returns.
enum CaptureFrameBatch<Frame: Sendable> {
    typealias OnFrame = @Sendable (UInt32, Frame) -> Void
    typealias OnError = @Sendable (Error) -> Void
    enum Failure: Error { case noDisplays, timedOut }

    private enum Event: Sendable {
        case started
        case frame(UInt32, Frame)
    }

    @MainActor
    static func collect(
        displays: Set<UInt32>,
        timeout: Duration = .seconds(4),
        start: @escaping @MainActor (@escaping OnFrame, @escaping OnError) async throws -> Void,
        onFailure: () -> Void
    ) async throws -> [UInt32: Frame] {
        var succeeded = false
        defer { if !succeeded { onFailure() } }
        guard !displays.isEmpty else { throw Failure.noDisplays }
        try Task.checkCancellation()

        let (events, sink) = AsyncThrowingStream<Event, Error>.makeStream()
        // A framework call can remain suspended even after cancellation. Keep
        // the deadline independent of startup and close this batch's sink once.
        let startup = Task {
            do {
                try Task.checkCancellation()
                try await start(
                    { id, frame in sink.yield(.frame(id, frame)) },
                    { error in sink.finish(throwing: error) }
                )
                sink.yield(.started)
            } catch {
                sink.finish(throwing: error)
            }
        }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            sink.finish(throwing: Failure.timedOut)
        }
        defer {
            sink.finish()
            startup.cancel()
            deadline.cancel()
        }

        var started = false
        var frames: [UInt32: Frame] = [:]
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .started:
                started = true
            case let .frame(id, frame):
                if displays.contains(id), frames[id] == nil { frames[id] = frame }
            }
            if started, frames.count == displays.count {
                succeeded = true
                return frames
            }
        }
        throw CancellationError()
    }
}
