import ScreenCaptureKit
import CoreGraphics
import CoreImage
import AppKit
import VideoToolbox

private typealias ScreenFrames = CaptureFrameBatch<CGImage>

/// All mutable callback state lives on the serial sample queue, including
/// reactivation after a filter update and errors from the stream delegate.
private final class SingleDisplayStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue: DispatchQueue
    private let displayID: CGDirectDisplayID
    private var onFrame: ScreenFrames.OnFrame?
    private var onError: ScreenFrames.OnError?
    private var failure: Error?
    private static let context = CIContext(options: nil)

    init(displayID: CGDirectDisplayID, onFrame: @escaping ScreenFrames.OnFrame, onError: @escaping ScreenFrames.OnError) {
        self.displayID = displayID
        self.onFrame = onFrame
        self.onError = onError
        queue = DispatchQueue(label: "com.baomi.pop.stream-queue-\(displayID)", qos: .userInteractive)
        super.init()
    }

    func cancel() {
        queue.async { [self] in
            failure = CancellationError()
            onFrame = nil
            onError = nil
        }
    }

    func reactivate(onFrame: @escaping ScreenFrames.OnFrame, onError: @escaping ScreenFrames.OnError) {
        // Drain samples queued before the filter change. A static display may
        // produce only one complete frame, so don't skip a fixed frame count.
        queue.async { [self] in
            if let failure {
                onError(failure)
                return
            }
            self.onFrame = onFrame
            self.onError = onError
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let onFrame else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let status = attachments.first?[SCStreamFrameInfo.status.rawValue as CFString] as? Int,
           status != SCFrameStatus.complete.rawValue { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Keep the display's tone mapping, falling back to Core Image if needed.
        var image: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &image) != noErr || image == nil {
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            image = Self.context.createCGImage(
                source, from: source.extent, format: .RGBA8,
                colorSpace: CGDisplayCopyColorSpace(displayID)
            )
        }
        guard let image else { return }
        self.onFrame = nil
        onFrame(displayID, image)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            failure = error
            onFrame = nil
            onError?(error)
            onError = nil
        }
    }
}

/// Keep streams running under the selection overlay to avoid changing EDR
/// headroom mid-capture. Reuse them only while the display layout matches.
@MainActor
final class ScreenStreamCapturer {
    static let shared = ScreenStreamCapturer()

    struct Display: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat

        @MainActor init(_ screen: NSScreen) {
            id = screen.displayID
            frame = screen.frame
            scale = screen.backingScaleFactor
        }
    }

    private struct Session {
        let display: Display
        let stream: SCStream
        let output: SingleDisplayStreamOutput
    }

    private var sessions: [Session] = []
    private var stopTask: Task<Void, Never>?

    private init() {}

    func capture(on displays: [Display]) async throws -> [CGDirectDisplayID: CGImage] {
        stopTask?.cancel()
        stopTask = nil
        if sessions.map(\.display) != displays { stopImmediately() }
        func collect(timeout: Duration) async throws -> [CGDirectDisplayID: CGImage] {
            try await ScreenFrames.collect(
                displays: Set(displays.map(\.id)), timeout: timeout,
                start: { onFrame, onError in
                    try await self.start(on: displays, onFrame: onFrame, onError: onError)
                },
                onFailure: { self.stopImmediately() }
            )
        }

        let deadline = ContinuousClock.now + .seconds(4)
        if !sessions.isEmpty {
            // A static display may send its only frame during the filter
            // update. Restart once within the original budget if it goes idle.
            do { return try await collect(timeout: .milliseconds(650)) }
            catch ScreenFrames.Failure.timedOut { try Task.checkCancellation() }
        }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw ScreenFrames.Failure.timedOut }
        return try await collect(timeout: remaining)
    }

    private func start(
        on displays: [Display],
        onFrame: @escaping ScreenFrames.OnFrame,
        onError: @escaping ScreenFrames.OnError
    ) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let requested = Set(displays.map(\.id))
        guard requested.count == displays.count, requested.isSubset(of: content.displays.map(\.displayID)) else {
            throw CaptureError.noDisplay
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let myApp = content.applications.first { $0.processID == pid }
        let myWindows = content.windows.filter { $0.owningApplication?.processID == pid }
        let reusable = sessions

        for (index, screen) in displays.enumerated() {
            guard let display = content.displays.first(where: { $0.displayID == screen.id }) else {
                throw CaptureError.noDisplay
            }
            let filter: SCContentFilter
            if let myApp {
                filter = SCContentFilter(display: display, excludingApplications: [myApp], exceptingWindows: [])
            } else {
                filter = SCContentFilter(display: display, excludingWindows: myWindows)
            }

            if !reusable.isEmpty {
                let session = reusable[index]
                try await session.stream.updateContentFilter(filter)
                try Task.checkCancellation()
                session.output.reactivate(onFrame: onFrame, onError: onError)
                continue
            }

            let config = SCStreamConfiguration()
            config.width = Int(CGFloat(display.width) * screen.scale)
            config.height = Int(CGFloat(display.height) * screen.scale)
            config.showsCursor = false
            config.captureResolution = .best
            if #available(macOS 15.0, *) {
                config.captureDynamicRange = .hdrLocalDisplay
            }

            let output = SingleDisplayStreamOutput(displayID: screen.id, onFrame: onFrame, onError: onError)
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            // Own the stream before suspending so even a hung start is cleaned up.
            sessions.append(Session(display: screen, stream: stream, output: output))
            try await stream.startCapture()
            if Task.isCancelled {
                // A timed-out start may succeed after its original stop request.
                stream.stopCapture(completionHandler: nil)
                throw CancellationError()
            }
        }
    }

    func stopDeferred() {
        stopTask?.cancel()
        stopTask = Task {
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard !Task.isCancelled else { return }
            self.stopImmediately()
        }
    }

    func stopImmediately() {
        stopTask?.cancel()
        stopTask = nil
        let oldSessions = sessions
        sessions.removeAll()
        for session in oldSessions {
            session.output.cancel()
            try? session.stream.removeStreamOutput(session.output, type: .screen)
            session.stream.stopCapture(completionHandler: nil)
        }
    }
}
