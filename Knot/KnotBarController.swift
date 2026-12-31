import AppKit
import ApplicationServices
import Combine
import Foundation

/// Controls Knot's compact menu-bar section. macOS 14–26 use the classic
/// status-item length mechanism; macOS 27 uses a runtime-resolved compatibility
/// backend because oversized status items no longer displace their neighbors.
@MainActor
final class KnotBarController: NSObject, ObservableObject, NSMenuDelegate {
    static let shared = KnotBarController()

    enum State { case revealed, collapsing, collapsed }

    @Published private(set) var state: State = .revealed
    @Published private(set) var compatibilityMessage: String?
    var isCollapsed: Bool { state == .collapsed }
    var willReveal: Bool { state != .revealed }

    private let settings = KnotBarSettingsStore.shared
    // Keep the boundary fixed when the symbol changes. On macOS 27 this
    // item's left edge is also the coordinate used for the AX scan.
    private let toggleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let separatorItem: NSStatusItem?
    private lazy var menu = contextMenu()
    private let expandedSeparatorLength: CGFloat = 20
    private var collapsedSeparatorLength: CGFloat = 2_000
    private let startupCollapse = KnotBarUpdateScheduler()
    private let autoHide = KnotBarUpdateScheduler()
    private let hoverDwell = KnotBarUpdateScheduler()
    private var hoverMonitor: Any?
    private var localHoverMonitor: Any?
    private var waitForMouseExit = false
    private var contextMenuIsOpen = false
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var latestRunningProcessIdentifiers = Set<pid_t>()
    private let settingsUpdateScheduler = KnotBarUpdateScheduler()
    private let assessmentRefreshScheduler = KnotBarUpdateScheduler()
    private lazy var assessment = KnotBarAssessmentSession(
        activate: { allowed, completion in
            KnotBarAssessmentActivate(
                (0...8).map(NSNumber.init(value:)),
                allowed.sorted()
            ) { error in
                // The Objective-C bridge delivers completion on the main queue.
                MainActor.assumeIsolated { completion(error) }
            } as AnyObject?
        },
        invalidate: { KnotBarAssessmentInvalidate($0) },
        onApplied: { [weak self] in
            guard let self, self.state == .collapsing else { return }
            self.state = .collapsed
            self.updateButton()
        },
        onFailure: { [weak self] message in
            self?.resetCollapse()
            self?.compatibilityMessage = message
        }
    )
    private let menuBarReader = KnotBarMenuBarReader()
    private lazy var menuBarMonitor = KnotBarMenuBarMonitor(
        timing: .init(),
        read: { [weak self] in await self?.readMenuBar() },
        onRead: { [weak self] snapshot in self?.didReadMenuBar(snapshot) }
    )
    let usesMacOS27Compatibility: Bool

    private override init() {
        usesMacOS27Compatibility = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        // Creating and immediately removing a second item triggers a visible
        // extra reflow on macOS 27. The chevron itself is the boundary there.
        separatorItem = usesMacOS27Compatibility ? nil : NSStatusBar.system.statusItem(withLength: 20)
        super.init()
        configureStatusItems()
    }

    func start() {
        guard !started else { return }
        started = true
        updateCollapsedLength()

        Publishers.CombineLatest4(
            settings.$isEnabled,
            settings.$isAutoHide,
            settings.$autoHideDelay,
            settings.$revealOnHover
        )
        .sink { [weak self] _ in self?.scheduleSettingsUpdate() }
        .store(in: &cancellables)

        settings.$separatorsHidden
            .sink { [weak self] _ in self?.scheduleSettingsUpdate() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.screenParametersChanged() }
            .store(in: &cancellables)

        if usesMacOS27Compatibility {
            // Accessory/menu-bar-only apps do not reliably emit workspace
            // launch notifications. The running-applications KVO list does.
            NSWorkspace.shared.publisher(for: \.runningApplications, options: [.initial, .new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self] applications in
                    self?.scheduleAssessmentRefresh(runningApplications: applications)
                }
                .store(in: &cancellables)

            let workspace = NSWorkspace.shared.notificationCenter
            workspace.publisher(for: NSWorkspace.didWakeNotification)
                .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.menuBarMonitor.layoutMayHaveChanged() }
                .store(in: &cancellables)
        }

        toggleItem.isVisible = true
        separatorItem?.isVisible = true
        if settings.isEnabled, settings.isAutoHide {
            startupCollapse.schedule(after: 1) { [weak self] in
                guard let self, self.started, self.settings.isEnabled, self.settings.isAutoHide,
                      !self.contextMenuIsOpen else { return }
                if self.isMouseInMenuBar {
                    self.scheduleAutoHide()
                } else {
                    self.collapse()
                }
            }
        }
    }

    func stop() {
        started = false
        startupCollapse.cancel()
        autoHide.cancel()
        removeHoverMonitor()
        cancellables.removeAll()
        settingsUpdateScheduler.cancel()
        latestRunningProcessIdentifiers.removeAll()
        resetCollapse()
    }

    func toggle() {
        startupCollapse.cancel()
        autoHide.cancel()
        hoverDwell.cancel()
        // Do not let the mouse which just clicked Hide immediately reveal it.
        waitForMouseExit = isMouseInMenuBar
        guard settings.isEnabled else {
            settings.setEnabled(true)
            collapse()
            return
        }
        willReveal ? reveal() : collapse()
    }

    func collapse() {
        guard started, settings.isEnabled, !willReveal else { return }
        autoHide.cancel()
        if usesMacOS27Compatibility {
            collapseOnMacOS27()
            return
        }
        updateCollapsedLength()
        separatorItem?.length = collapsedSeparatorLength
        state = .collapsed
        updateButton()
    }

    func reveal() {
        guard willReveal else { return }
        resetCollapse(userReveal: true)
        scheduleAutoHide()
    }

    private func resetCollapse(userReveal: Bool = false) {
        assessmentRefreshScheduler.cancel()
        hoverDwell.cancel()
        menuBarMonitor.stop()
        if userReveal { assessment.reveal() } else { assessment.stop() }
        compatibilityMessage = nil
        separatorItem?.length = expandedSeparatorLength
        state = .revealed
        updateSeparatorAppearance()
        updateButton()
    }

    private func configureStatusItems() {
        toggleItem.autosaveName = "KnotBarExpandCollapse"
        separatorItem?.autosaveName = "KnotBarSeparator"

        if let button = toggleItem.button {
            button.target = self
            button.action = #selector(togglePressed(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Knot Bar — click to hide or reveal menu bar items"
            button.setAccessibilityTitle("Knot.Bar.Toggle")
        }
        toggleItem.behavior = .removalAllowed
        if let button = separatorItem?.button {
            button.image = separatorImage()
            button.image?.isTemplate = true
            button.toolTip = "Items to the left belong to Knot Bar's hidden section"
            button.setAccessibilityTitle("Knot.Bar.Separator")
        }
        separatorItem?.behavior = .removalAllowed
        separatorItem?.menu = menu
        updateButton()
    }

    @objc private func togglePressed(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            menu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: sender.bounds.minY - 4),
                in: sender
            )
        } else {
            toggle()
        }
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let toggle = NSMenuItem(title: "Hide / Reveal Items", action: #selector(toggleMenuAction), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open Knot", action: #selector(openKnotMenuAction), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenuAction), keyEquivalent: ",")
        settings.keyEquivalentModifierMask = .command
        settings.target = self
        menu.addItem(settings)
        let updates = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(AppUpdater.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updates.target = AppUpdater.shared
        updates.isEnabled = AppUpdater.shared.canCheckForUpdates
        menu.addItem(updates)
        menu.addItem(.separator())
        let disable = NSMenuItem(title: "Disable Knot Bar", action: #selector(disableMenuAction), keyEquivalent: "")
        disable.target = self
        menu.addItem(disable)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Knot", action: #selector(quitMenuAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        contextMenuIsOpen = true
        startupCollapse.cancel()
        autoHide.cancel()
        hoverDwell.cancel()
        for item in menu.items where item.action == #selector(AppUpdater.checkForUpdates(_:)) {
            item.isEnabled = AppUpdater.shared.canCheckForUpdates
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        contextMenuIsOpen = false
        scheduleAutoHide()
    }

    @objc private func toggleMenuAction() { toggle() }
    @objc private func openKnotMenuAction() { AppDelegate.shared?.togglePanel() }
    @objc private func openSettingsMenuAction() { AppDelegate.shared?.showSettings() }
    @objc private func disableMenuAction() { settings.setEnabled(false) }
    @objc private func quitMenuAction() { NSApp.terminate(nil) }

    private func scheduleSettingsUpdate() {
        // @Published emits in willSet. Reconcile once after all setters finish,
        // including updates triggered together by a settings binding.
        settingsUpdateScheduler.schedule { [weak self] in
            guard let self, self.started else { return }
            self.settingsChanged()
            self.updateSeparatorAppearance()
        }
    }

    private func settingsChanged() {
        if settings.isEnabled {
            if !settings.isAutoHide { startupCollapse.cancel() }
            updateButton()
            configureHoverMonitor()
            scheduleAutoHide()
        } else {
            startupCollapse.cancel()
            autoHide.cancel()
            removeHoverMonitor()
            resetCollapse()
        }
    }

    private func screenParametersChanged() {
        if usesMacOS27Compatibility {
            // The current assertion is valid while displays reconfigure. Only
            // replace it if a fresh snapshot actually changes the allowlist.
            menuBarMonitor.layoutMayHaveChanged()
            return
        }
        let wasCollapsed = isCollapsed
        updateCollapsedLength()
        if wasCollapsed { separatorItem?.length = collapsedSeparatorLength }
    }

    private func updateCollapsedLength() {
        let widestScreen = NSScreen.screens.map { $0.frame.width }.max() ?? 1_728
        collapsedSeparatorLength = max(500, min(widestScreen * 2, 10_000))
    }

    private func updateButton() {
        let symbol = isCollapsed ? "chevron.right" : "chevron.left"
        toggleItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Knot Bar")
        toggleItem.button?.appearsDisabled = !settings.isEnabled
    }

    private func updateSeparatorAppearance() {
        guard !usesMacOS27Compatibility else { return }
        separatorItem?.button?.isHidden = settings.separatorsHidden
    }

    // MARK: - macOS 27 compatibility

    /// macOS 27 no longer lets an oversized NSStatusItem push neighboring
    /// items off-screen. It does expose a system-owned menu-bar policy object,
    /// so we build an allowlist from the items currently to the chevron's
    /// right. Everything is resolved at runtime and fails open.
    private func collapseOnMacOS27() {
        guard AXIsProcessTrusted() else {
            compatibilityMessage = "Accessibility access is required on macOS 27."
            return
        }
        guard KnotBarAssessmentIsAvailable() else {
            compatibilityMessage = "Knot Bar is not available on this macOS 27 build."
            return
        }

        compatibilityMessage = nil
        state = .collapsing
        assessment.cancelPendingReveal()
        menuBarMonitor.start()
    }

    private func scheduleAssessmentRefresh(runningApplications: [NSRunningApplication]) {
        let processIdentifiers = Set(runningApplications.map(\.processIdentifier))
        if processIdentifiers != latestRunningProcessIdentifiers {
            latestRunningProcessIdentifiers = processIdentifiers
            menuBarMonitor.layoutMayHaveChanged()
        }
        guard assessment.policy != nil else { return }
        // Coalesce a launch and its helper processes. Read the latest list
        // just before updating, including when the old assertion is pending.
        assessmentRefreshScheduler.schedule(after: 0.2) { [weak self] in
            guard let self, self.started, self.settings.isEnabled, self.willReveal,
                  let policy = self.assessment.policy else { return }
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            let refreshed = policy.updatingRunningApplications(running)
            if refreshed != policy { self.assessment.apply(refreshed) }
        }
    }

    private func readMenuBar() async -> KnotBarVisibilityPolicy? {
        // A group moving across the chevron is not a new placement. A scan
        // can also span a whole transition while waiting on accessibility IPC.
        guard !assessment.isTransitioning, let request = menuBarReadRequest() else { return nil }
        let revision = assessment.layoutRevision
        let snapshot = await menuBarReader.read(request)
        guard assessment.layoutRevision == revision else { return nil }
        return snapshot
    }

    private func menuBarReadRequest() -> KnotBarMenuBarReadRequest? {
        guard started, settings.isEnabled,
              let boundaryX = toggleItem.button?.window?.frame.minX else { return nil }
        let applications = NSWorkspace.shared.runningApplications
        guard let agent = applications.first(where: { $0.bundleIdentifier == "com.apple.MenuBarAgent" }) else {
            return nil
        }
        var bundles: [pid_t: String] = [:]
        for app in applications where app.processIdentifier > 0 {
            if let bundleID = app.bundleIdentifier { bundles[app.processIdentifier] = bundleID }
        }
        return KnotBarMenuBarReadRequest(
            agentPID: agent.processIdentifier,
            bundleIdentifiersByPID: bundles,
            ownBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.baomi.knot",
            boundaryX: boundaryX
        )
    }

    private func didReadMenuBar(_ snapshot: KnotBarVisibilityPolicy?) {
        guard started, settings.isEnabled, menuBarMonitor.isRunning else { return }
        guard let snapshot else {
            // Transient failures while collapsed should not reveal everything.
            if assessment.policy == nil {
                resetCollapse()
                compatibilityMessage = "Could not read the menu bar. Check Accessibility access and try again."
            }
            return
        }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let refreshed = (assessment.policy ?? snapshot).updatingRunningApplications(
            running,
            newlyHidden: snapshot.hidden
        )
        guard refreshed != assessment.policy else { return }
        assessment.apply(refreshed)
    }

    private func separatorImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 5, height: 18), flipped: false) { rect in
            NSColor.labelColor.setFill()
            NSRect(x: rect.midX - 0.5, y: 2, width: 1, height: rect.height - 4).fill()
            return true
        }
        return image
    }

    private func scheduleAutoHide() {
        autoHide.cancel()
        guard started, settings.isEnabled, settings.isAutoHide, !willReveal, !contextMenuIsOpen else { return }
        autoHide.schedule(after: settings.autoHideDelay) { [weak self] in
            guard let self, self.started, self.settings.isAutoHide, !self.contextMenuIsOpen else { return }
            if self.isMouseInMenuBar {
                self.scheduleAutoHide()
            } else {
                self.collapse()
            }
        }
    }

    private var isMouseInMenuBar: Bool {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            mouse.x >= screen.frame.minX && mouse.x < screen.frame.maxX
                && mouse.y >= screen.visibleFrame.maxY && mouse.y <= screen.frame.maxY
        }
    }

    private func configureHoverMonitor() {
        removeHoverMonitor()
        guard settings.revealOnHover else { return }
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.mouseMoved()
        }
        localHoverMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.mouseMoved()
            return event
        }
    }

    private func mouseMoved() {
        guard isMouseInMenuBar else {
            waitForMouseExit = false
            hoverDwell.cancel()
            return
        }
        guard isCollapsed, !waitForMouseExit, !contextMenuIsOpen else { return }
        hoverDwell.schedule(after: 0.5) { [weak self] in
            guard let self, self.started, self.settings.isEnabled, self.settings.revealOnHover,
                  self.isCollapsed, self.isMouseInMenuBar, !self.waitForMouseExit, !self.contextMenuIsOpen else { return }
            self.reveal()
        }
    }

    private func removeHoverMonitor() {
        if let hoverMonitor { NSEvent.removeMonitor(hoverMonitor) }
        if let localHoverMonitor { NSEvent.removeMonitor(localHoverMonitor) }
        hoverMonitor = nil
        localHoverMonitor = nil
        hoverDwell.cancel()
    }
}
