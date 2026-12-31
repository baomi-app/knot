import AppKit
import CoreGraphics
import Foundation

@MainActor
enum ClipboardPasteCoordinator {
    enum Result { case scheduled, permissionRequired, unavailable }

    static func paste(to application: NSRunningApplication?, changeCount: Int) -> Result {
        let knotPID = ProcessInfo.processInfo.processIdentifier
        guard let application, !application.isTerminated,
              application.processIdentifier > 0,
              application.processIdentifier != knotPID else {
            return .unavailable
        }
        guard WindowManager.isTrusted(prompt: true) else { return .permissionRequired }
        let target = ClipboardPasteTarget(pid: application.processIdentifier, changeCount: changeCount)
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false),
              changeCount == NSPasteboard.general.changeCount,
              application.activate() else { return .unavailable }
        let deadline = ContinuousClock.now + .milliseconds(600)
        Task { @MainActor in
            // Give the panel a chance to close. An activation request can take
            // several run-loop turns, especially when switching Spaces.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard ContinuousClock.now < deadline else { return }
                switch target.decision(
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    knotPID: knotPID,
                    isTerminated: application.isTerminated,
                    changeCount: NSPasteboard.general.changeCount
                ) {
                case .wait: continue
                case .cancel: return
                case .paste:
                    keyDown.flags = .maskCommand
                    keyUp.flags = .maskCommand
                    // A focus switch after the check cannot redirect the shortcut.
                    keyDown.postToPid(target.pid)
                    keyUp.postToPid(target.pid)
                    return
                }
            }
        }
        return .scheduled
    }
}

struct ClipboardPasteTarget {
    enum Decision { case wait, paste, cancel }
    let pid: pid_t
    let changeCount: Int

    func decision(frontmostPID: pid_t?, knotPID: pid_t, isTerminated: Bool, changeCount: Int) -> Decision {
        guard !isTerminated, pid > 0, pid != knotPID, self.changeCount == changeCount else { return .cancel }
        if frontmostPID == pid { return .paste }
        return frontmostPID == nil || frontmostPID == knotPID ? .wait : .cancel
    }
}
