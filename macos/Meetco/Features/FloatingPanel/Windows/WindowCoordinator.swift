import AppKit
import SwiftUI

/// Creates and manages Meetco's windows (control bar, main panel, settings, onboarding)
/// and keeps them in sync with `AppState` and `SettingsStore`.
@MainActor
final class WindowCoordinator {
    private enum SizeKeys {
        static let expanded = "window.expandedSize"
        static let compact = "window.compactSize"
        /// Frame of the floating panel before it was docked, restored when undocking.
        static let freeFrame = "window.freeFrame"
        static let dockedWidth = "window.dockedWidth"
        /// Set while docked, so a launch in another layout doesn't keep the saved full-height frame.
        static let wasDocked = "window.wasDocked"
    }

    static let defaultExpandedSize = NSSize(width: 600, height: 400)
    static let defaultCompactSize = NSSize(width: 440, height: 220)
    static let sidebarWidth: CGFloat = 201
    static let defaultDockedWidth: CGFloat = 420
    /// Space between the toolbar and the panel in the stacked layout, and around a docked panel.
    static let stackGap: CGFloat = 6
    static let dockInset: CGFloat = 8

    private let environment: AppEnvironment
    private var controlBar: FloatingPanel?
    private var mainPanel: FloatingPanel?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var appliedCompact: Bool?
    private var appliedSidebar = false
    private var appliedLayout: PanelLayout?
    private var appliedDockEdge: DockEdge?
    private var observers: [NSObjectProtocol] = []

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    private var actions: AppActions {
        AppActions(
            openSettings: { [weak self] in self?.showSettings() },
            openOnboarding: { [weak self] in self?.showOnboarding() },
            closeOnboarding: { [weak self] in self?.closeOnboarding() }
        )
    }

    func start() {
        buildControlBar()
        buildMainPanel()
        observeContinuously { [weak self] in self?.applyState() }

        let canTranscribe = environment.settings.transcriptionProvider == .onDevice || environment.keyProvider.hasKey
        if !canTranscribe || !environment.settings.hasCompletedOnboarding {
            showOnboarding()
        }
    }

    // MARK: Building

    private func buildControlBar() {
        let panel = FloatingPanel.makeControlBar()
        let root = ControlBarView().meetcoEnvironment(environment, actions: actions)
        let sizing = NSHostingView(rootView: root)
        let size = sizing.fittingSize
        panel.contentView = GlassContainer.make(rootView: root, cornerRadius: Theme.barCornerRadius)
        panel.setContentSize(size)

        if !panel.setFrameUsingName("MeetcoControlBar"), let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 12))
        }
        panel.setFrameAutosaveName("MeetcoControlBar")
        controlBar = panel
    }

    private func buildMainPanel() {
        let compact = environment.appState.isCompact
        let size = storedSize(compact: compact)
        let panel = FloatingPanel.makeMainPanel(size: size)
        let root = MainPanelView()
            .meetcoEnvironment(environment, actions: actions)
            .ignoresSafeArea()
        panel.contentView = GlassContainer.make(rootView: root, cornerRadius: Theme.panelCornerRadius)

        if !panel.setFrameUsingName("MeetcoMainPanel"), let screen = NSScreen.main?.visibleFrame {
            panel.setFrame(
                NSRect(x: screen.maxX - size.width - 24, y: screen.maxY - size.height - 76, width: size.width, height: size.height),
                display: false
            )
        }
        panel.setFrameAutosaveName("MeetcoMainPanel")
        appliedCompact = compact

        observe(NSWindow.didEndLiveResizeNotification, object: panel) { $0.panelDidEndLiveResize() }
        // Keeps the toolbar centred above the panel in the stacked layout.
        observe(NSWindow.didMoveNotification, object: panel) { $0.alignControlBarIfStacked() }
        observe(NSWindow.didResizeNotification, object: panel) { $0.alignControlBarIfStacked() }
        observe(NSApplication.didChangeScreenParametersNotification, object: nil) { coordinator in
            if coordinator.appliedLayout == .docked { coordinator.snapDocked() }
        }
        mainPanel = panel
    }

    private func observe(_ name: Notification.Name, object: AnyObject?, _ handler: @escaping @MainActor (WindowCoordinator) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { handler(self) } }
        })
    }

    // MARK: State sync

    private func applyState() {
        let settings = environment.settings
        let state = environment.appState

        switch settings.appearance {
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .system: NSApp.appearance = nil
        }

        for panel in [controlBar, mainPanel].compactMap({ $0 }) {
            if let content = panel.contentView { GlassContainer.applyTint(settings.glassTint, to: content) }
            panel.level = settings.alwaysOnTop ? .floating : .normal
            panel.collectionBehavior = settings.showOnAllSpaces
                ? [.canJoinAllSpaces, .fullScreenAuxiliary]
                : [.moveToActiveSpace, .fullScreenAuxiliary]
            // Best effort: some capture tools on recent macOS versions ignore this flag.
            panel.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }

        let layout = settings.panelLayout
        if state.usesControlBar != layout.usesControlBar { state.usesControlBar = layout.usesControlBar }

        if appliedLayout != layout {
            applyLayout(layout)
        }
        if layout == .docked, appliedDockEdge != settings.dockEdge {
            appliedDockEdge = settings.dockEdge
            snapDocked()
        }

        // In the stacked layout the panel is a child of the toolbar, so show the toolbar first.
        setVisible(controlBar, layout.usesControlBar && state.isControlBarVisible)
        setVisible(mainPanel, state.isPanelVisible)
        if layout == .stacked { keepPanelAttached() }

        if layout != .docked, appliedCompact != state.isCompact {
            applyCompact(state.isCompact)
        }
        let wantsSidebar = state.showsSidebar && (!state.isCompact || layout == .docked)
        if wantsSidebar != appliedSidebar {
            applySidebar(wantsSidebar)
        }
    }

    // MARK: Layouts

    private func applyLayout(_ layout: PanelLayout) {
        guard let panel = mainPanel, let bar = controlBar else { return }
        let previous = appliedLayout
        appliedLayout = layout

        if previous == .stacked { bar.removeChildWindow(panel) }
        let wasDocked = previous == .docked || (previous == nil && UserDefaults.standard.bool(forKey: SizeKeys.wasDocked))
        UserDefaults.standard.set(layout == .docked, forKey: SizeKeys.wasDocked)
        if wasDocked && layout != .docked {
            // Back to the floating frame the panel had before it was docked.
            appliedSidebar = false
            let stored = UserDefaults.standard.string(forKey: SizeKeys.freeFrame).map(NSRectFromString)
            let frame: NSRect
            if let stored, stored.width >= 300, stored.height >= 150, !looksDocked(stored, on: panel) {
                frame = stored
            } else {
                let size = storedSize(compact: environment.appState.isCompact)
                let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
                frame = NSRect(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 76, width: size.width, height: size.height)
                appliedCompact = environment.appState.isCompact
            }
            panel.setFrame(frame, display: true, animate: panel.isVisible)
        }

        panel.isMovable = layout != .docked
        panel.isMovableByWindowBackground = layout != .docked

        switch layout {
        case .separate, .unified:
            break
        case .stacked:
            attachPanelBelowControlBar()
        case .docked:
            if previous != nil, previous != .docked, !looksDocked(panel.frame, on: panel) {
                var free = panel.frame
                free.size = sizeWithoutSidebar(free.size)
                UserDefaults.standard.set(NSStringFromRect(free), forKey: SizeKeys.freeFrame)
            }
            appliedDockEdge = environment.settings.dockEdge
            snapDocked()
        }
    }

    /// Moves the panel right under the toolbar (keeping both on screen) and links them.
    private func attachPanelBelowControlBar() {
        guard let panel = mainPanel, let bar = controlBar else { return }
        let visible = (panel.screen ?? bar.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        var frame = panel.frame
        frame.origin.y = min(frame.origin.y, visible.maxY - bar.frame.height - Self.stackGap - frame.height)
        frame.origin.y = max(frame.origin.y, visible.minY)
        panel.setFrame(frame, display: true)
        alignControlBar(to: panel)
        bar.addChildWindow(panel, ordered: .above)
    }

    /// Re-links the panel after it was hidden and shown again (ordering out detaches child windows).
    private func keepPanelAttached() {
        guard let panel = mainPanel, let bar = controlBar, panel.isVisible, bar.isVisible,
              bar.childWindows?.contains(panel) != true else { return }
        alignControlBar(to: panel)
        bar.addChildWindow(panel, ordered: .above)
    }

    private func alignControlBarIfStacked() {
        guard appliedLayout == .stacked, let panel = mainPanel else { return }
        alignControlBar(to: panel)
    }

    /// Centres the toolbar above the panel. Dragging the toolbar moves the panel with it
    /// (child window); this handles the other direction, when the panel itself moves or resizes.
    private func alignControlBar(to panel: NSWindow) {
        guard let bar = controlBar else { return }
        let origin = NSPoint(
            x: (panel.frame.midX - bar.frame.width / 2).rounded(),
            y: panel.frame.maxY + Self.stackGap
        )
        guard bar.frame.origin != origin else { return }
        // Detach while moving so the parent doesn't drag the panel along.
        let attached = bar.childWindows?.contains(panel) == true
        if attached { bar.removeChildWindow(panel) }
        bar.setFrameOrigin(origin)
        if attached { bar.addChildWindow(panel, ordered: .above) }
    }

    /// Pins the panel to the chosen screen edge at full height.
    private func snapDocked() {
        guard let panel = mainPanel else { return }
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let width = min(dockedWidth + (appliedSidebar ? Self.sidebarWidth : 0), visible.width - Self.dockInset * 2)
        let x = environment.settings.dockEdge == .right
            ? visible.maxX - width - Self.dockInset
            : visible.minX + Self.dockInset
        let frame = NSRect(x: x, y: visible.minY + Self.dockInset, width: width, height: visible.height - Self.dockInset * 2)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }

    /// A frame that spans (almost) the full screen height, i.e. a docked frame that must not be restored as a floating one.
    private func looksDocked(_ frame: NSRect, on panel: NSWindow) -> Bool {
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        return frame.height >= visible.height - Self.dockInset * 2 - 4
    }

    private var dockedWidth: CGFloat {
        let stored = UserDefaults.standard.double(forKey: SizeKeys.dockedWidth)
        return stored >= 300 ? stored : Self.defaultDockedWidth
    }

    private func panelDidEndLiveResize() {
        guard let panel = mainPanel else { return }
        if appliedLayout == .docked {
            UserDefaults.standard.set(Double(sizeWithoutSidebar(panel.frame.size).width), forKey: SizeKeys.dockedWidth)
            snapDocked()
        } else {
            rememberCurrentSize()
        }
    }

    private func setVisible(_ panel: NSPanel?, _ visible: Bool) {
        guard let panel else { return }
        if visible && !panel.isVisible {
            panel.orderFrontRegardless()
        } else if !visible && panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func applyCompact(_ compact: Bool) {
        guard let panel = mainPanel else { return }
        if let previous = appliedCompact { saveSize(sizeWithoutSidebar(panel.frame.size), compact: previous) }
        appliedCompact = compact
        appliedSidebar = false
        let size = storedSize(compact: compact)
        // Keep the top-left corner anchored while resizing.
        let frame = NSRect(x: panel.frame.minX, y: panel.frame.maxY - size.height, width: size.width, height: size.height)
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }

    /// Widens/narrows the panel so opening the sidebar doesn't squeeze the answer.
    private func applySidebar(_ visible: Bool) {
        appliedSidebar = visible
        guard let panel = mainPanel else { return }
        if appliedLayout == .docked { return snapDocked() }
        var frame = panel.frame
        frame.size.width += visible ? Self.sidebarWidth : -Self.sidebarWidth
        frame.size.width = max(panel.minSize.width, frame.size.width)
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }

    private func rememberCurrentSize() {
        guard let panel = mainPanel, let compact = appliedCompact else { return }
        saveSize(sizeWithoutSidebar(panel.frame.size), compact: compact)
    }

    private func sizeWithoutSidebar(_ size: NSSize) -> NSSize {
        appliedSidebar ? NSSize(width: size.width - Self.sidebarWidth, height: size.height) : size
    }

    private func storedSize(compact: Bool) -> NSSize {
        let key = compact ? SizeKeys.compact : SizeKeys.expanded
        if let string = UserDefaults.standard.string(forKey: key) {
            let size = NSSizeFromString(string)
            if size.width >= 300 && size.height >= 150 { return size }
        }
        return compact ? Self.defaultCompactSize : Self.defaultExpandedSize
    }

    private func saveSize(_ size: NSSize, compact: Bool) {
        UserDefaults.standard.set(NSStringFromSize(size), forKey: compact ? SizeKeys.compact : SizeKeys.expanded)
    }

    // MARK: Settings & onboarding

    func showSettings() {
        if settingsWindow == nil {
            let controller = NSHostingController(rootView: SettingsView().meetcoEnvironment(environment, actions: actions)
                .environment(\.settingsDependencies, SettingsDependencies(
                    keyProvider: environment.keyProvider,
                    client: environment.openAI,
                    archive: environment.archive,
                    keys: environment.keys,
                    modelListers: environment.modelListers
                )))
            let window = NSWindow(contentViewController: controller)
            window.title = "Meetco Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 600, height: 560))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func showOnboarding() {
        // Floating panels sit above normal windows; keep them out of the way during setup.
        environment.appState.isPanelVisible = false
        environment.appState.isControlBarVisible = false
        if onboardingWindow == nil {
            let controller = NSHostingController(rootView: OnboardingView().meetcoEnvironment(environment, actions: actions)
                .environment(\.settingsDependencies, SettingsDependencies(
                    keyProvider: environment.keyProvider,
                    client: environment.openAI,
                    archive: environment.archive,
                    keys: environment.keys,
                    modelListers: environment.modelListers
                )))
            let window = NSWindow(contentViewController: controller)
            window.title = "Welcome to Meetco"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 560, height: 680))
            window.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.environment.appState.isControlBarVisible = true
                    self?.environment.appState.isPanelVisible = true
                }
            }
            onboardingWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }

    func closeOnboarding() {
        onboardingWindow?.close()
        environment.appState.isControlBarVisible = true
        environment.appState.isPanelVisible = true
    }
}
