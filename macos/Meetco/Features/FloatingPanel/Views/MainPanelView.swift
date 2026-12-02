import SwiftUI

/// Root of the floating glass panel. Focused by default: a slim header and the live answer.
/// The tools sidebar is optional (toggle in the header).
struct MainPanelView: View {
    @Environment(AppState.self) private var appState
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if settings.panelLayout.usesControlBar {
                    PanelHeader()
                } else {
                    UnifiedPanelHeader()
                }
            }
            .contextMenu { LayoutMenu() }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack(spacing: 0) {
                if appState.showsSidebar && (!appState.isCompact || settings.panelLayout == .docked) {
                    SidebarView()
                        .frame(width: 200)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    Rectangle().fill(Theme.hairline).frame(width: 1)
                }
                Group {
                    switch appState.selectedTab {
                    case .answers: LiveAnswerView()
                    case .transcript: TranscriptView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.18), value: appState.showsSidebar)
    }
}

/// Header for layouts without the floating toolbar: the toolbar's controls, tabs and panel toggles in one row.
struct UnifiedPanelHeader: View {
    @Environment(AppState.self) private var appState
    @Environment(MeetingSessionController.self) private var session
    @Environment(SuggestionEngine.self) private var suggestions
    @Environment(SettingsStore.self) private var settings
    @Environment(\.appActions) private var actions

    var body: some View {
        // Falls back to icon-only tabs, then drops secondary tools, as the panel narrows.
        ViewThatFits(in: .horizontal) {
            row(iconTabs: false, showsAllTools: true)
            row(iconTabs: true, showsAllTools: true)
            row(iconTabs: true, showsAllTools: false)
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 42)
    }

    private func row(iconTabs: Bool, showsAllTools: Bool) -> some View {
        HStack(spacing: 2) {
            ListenButton()
                .padding(.trailing, 2)
            IconButton(
                systemName: session.isMicrophoneMuted ? "mic.slash" : "mic",
                help: session.isMicrophoneMuted ? "Unmute microphone" : "Mute microphone",
                isActive: session.isMicrophoneMuted,
                size: 26
            ) {
                session.isMicrophoneMuted.toggle()
            }
            .disabled(!settings.captureMode.includesMicrophone)
            IconButton(systemName: "quote.bubble", help: "What should I say? (⌃⌥A)", size: 26) {
                appState.show(.answers)
                suggestions.whatShouldISay()
            }
            if showsAllTools {
                IconButton(
                    systemName: suggestions.pendingScreenContext == nil ? "camera.viewfinder" : "photo.badge.checkmark",
                    help: "Capture screen as context for the next answer",
                    isActive: suggestions.pendingScreenContext != nil,
                    size: 26
                ) {
                    suggestions.captureScreenContext()
                    appState.show(.answers)
                }
                .disabled(suggestions.isCapturingScreen)
            }

            Spacer(minLength: 10)
            TabSwitcher(compact: true, iconOnly: iconTabs)
            Spacer(minLength: 10)

            PanelSizeButtons(size: 26)
            IconButton(systemName: "gearshape", help: "Settings", size: 26) {
                actions.openSettings()
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Sidebar and compact/expanded toggles, shared by both headers.
struct PanelSizeButtons: View {
    @Environment(AppState.self) private var appState
    @Environment(SettingsStore.self) private var settings
    var size: CGFloat = 24

    var body: some View {
        let docked = settings.panelLayout == .docked
        if !appState.isCompact || docked {
            IconButton(systemName: "sidebar.left", help: "Tools: people, recap, questions to ask, history", isActive: appState.showsSidebar, size: size) {
                appState.showsSidebar.toggle()
            }
        }
        if !docked {
            IconButton(
                systemName: appState.isCompact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                help: appState.isCompact ? "Larger panel (⌃⌥C)" : "Smaller panel (⌃⌥C)",
                size: size
            ) {
                appState.isCompact.toggle()
            }
        }
    }
}

/// Right-click menu to switch layouts without opening Settings.
struct LayoutMenu: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Picker("Layout", selection: $settings.panelLayout) {
            ForEach(PanelLayout.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        if settings.panelLayout == .docked {
            Picker("Dock to", selection: $settings.dockEdge) {
                ForEach(DockEdge.allCases) { Text($0.title).tag($0) }
            }
        }
    }
}

/// Slim header: listening status, tabs, tools and size toggles.
struct PanelHeader: View {
    @Environment(AppState.self) private var appState
    @Environment(MeetingSessionController.self) private var session

    var body: some View {
        HStack(spacing: 8) {
            Button {
                session.toggleListening()
            } label: {
                HStack(spacing: 6) {
                    RecordingDot(isActive: session.isListening)
                    Group {
                        if session.isListening, let start = session.startedAt {
                            ElapsedTimeText(start: start)
                        } else {
                            Text(session.isBusy ? "…" : "Not listening")
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(session.isListening ? "Stop listening (⌃⌥L)" : "Start listening (⌃⌥L)")

            Spacer(minLength: 8)
            TabSwitcher(compact: true)
            Spacer(minLength: 8)

            PanelSizeButtons()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }
}

/// Segmented control styled for glass surfaces.
struct TabSwitcher: View {
    @Environment(AppState.self) private var appState
    @Namespace private var selection
    var compact = false
    var iconOnly = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PanelTab.allCases) { tab in
                let isSelected = appState.selectedTab == tab
                Button {
                    withAnimation(.snappy(duration: 0.2)) { appState.selectedTab = tab }
                } label: {
                    Group {
                        if iconOnly {
                            Image(systemName: tab.systemImage).frame(width: 18)
                        } else {
                            Text(tab.title)
                        }
                    }
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .padding(.horizontal, compact ? 9 : 11)
                        .padding(.vertical, compact ? 3 : 4)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(Theme.selectedFill)
                                    .matchedGeometryEffect(id: "tab", in: selection)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(tab.title)
            }
        }
        .padding(2)
        .background(Capsule(style: .continuous).fill(Theme.subtleFill))
        .overlay(Capsule(style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}
