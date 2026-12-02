import SwiftUI

struct GeneralSettingsView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                PanelLayoutPicker(selection: $settings.panelLayout, tint: settings.glassTint)
                    .padding(.vertical, 4)
                if settings.panelLayout == .docked {
                    Picker("Dock to", selection: $settings.dockEdge) {
                        ForEach(DockEdge.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            } header: {
                Text("Layout")
            } footer: {
                Text("Right-click the toolbar or the panel's header to switch layouts at any time.")
                    .foregroundStyle(.secondary)
            }

            Section("Appearance") {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Glass color") {
                    GlassTintPicker(selection: $settings.glassTint)
                }
                Picker("Default panel size", selection: $settings.defaultPanelSize) {
                    ForEach(PanelSize.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            Section {
                Toggle("Keep Meetco above other windows", isOn: $settings.alwaysOnTop)
                Toggle("Show on all Spaces and over full-screen meetings", isOn: $settings.showOnAllSpaces)
                Toggle("Keep Meetco out of my screen shares when presenting", isOn: $settings.hideFromScreenSharing)
                HStack {
                    Button("Show Panel") { appState.isPanelVisible = true; appState.isControlBarVisible = true }
                    Button("Reset Window Positions") { resetWindowPositions() }
                }
            } header: {
                Text("Floating windows")
            } footer: {
                Text("Off by default. Keeps the panel from cluttering slides you share. This is best effort: some apps and recent macOS versions still capture all windows, so check before presenting.")
                    .foregroundStyle(.secondary)
            }

            Section("Transcript") {
                Toggle("Automatically scroll to the latest speech", isOn: $settings.autoScrollTranscript)
                Toggle("Start each listening session with a clean transcript", isOn: $settings.clearTranscriptOnNewSession)
            }
        }
        .formStyle(.grouped)
    }

    private func resetWindowPositions() {
        for name in ["MeetcoControlBar", "MeetcoMainPanel"] {
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(name)")
        }
        UserDefaults.standard.removeObject(forKey: "window.expandedSize")
        UserDefaults.standard.removeObject(forKey: "window.compactSize")
    }
}

/// Row of colour swatches for the floating panels' glass tint.
private struct GlassTintPicker: View {
    @Binding var selection: GlassTint

    var body: some View {
        HStack(spacing: 8) {
            ForEach(GlassTint.allCases) { tint in
                Button { selection = tint } label: {
                    swatch(for: tint)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                        .padding(3)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: selection == tint ? 2 : 0))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(tint.title)
                .accessibilityLabel(tint.title)
                .accessibilityAddTraits(selection == tint ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private func swatch(for tint: GlassTint) -> some View {
        if tint == .neutral {
            Circle().fill(LinearGradient(stops: [
                .init(color: .black, location: 0.5), .init(color: .white, location: 0.5),
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
        } else {
            Circle().fill(Color(nsColor: GlassContainer.swatchColor(for: tint)))
        }
    }
}

/// Visual layout chooser: a miniature screen for each layout, macOS System Settings style.
private struct PanelLayoutPicker: View {
    @Binding var selection: PanelLayout
    let tint: GlassTint

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(PanelLayout.allCases) { layout in
                    let isSelected = selection == layout
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { selection = layout }
                    } label: {
                        VStack(spacing: 7) {
                            LayoutThumbnail(layout: layout, accent: accent, isSelected: isSelected)
                                .frame(height: 70)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isSelected ? 2.5 : 0.5)
                                )
                                .shadow(color: .black.opacity(isSelected ? 0.12 : 0.05), radius: isSelected ? 4 : 1.5, y: 1)
                            Text(layout.title)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(layout.detail)
                    .accessibilityLabel(layout.title)
                    .accessibilityHint(layout.detail)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            Text(selection.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
        }
    }

    private var accent: Color {
        tint == .neutral ? Color.primary : Color(nsColor: GlassContainer.swatchColor(for: tint))
    }
}

/// A tiny desktop with Meetco's windows drawn in the given layout.
private struct LayoutThumbnail: View {
    let layout: PanelLayout
    let accent: Color
    let isSelected: Bool

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            ZStack(alignment: .topLeading) {
                // Wallpaper with a faint meeting window behind Meetco.
                LinearGradient(
                    colors: [accent.opacity(0.22), accent.opacity(0.06), Color.primary.opacity(0.04)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: w * 0.5, height: h * 0.56)
                    .offset(x: w * 0.07, y: h * 0.28)

                switch layout {
                case .separate:
                    toolbar(width: w * 0.36).offset(x: w * 0.1, y: h * 0.1)
                    panel(width: w * 0.42, height: h * 0.52, header: false).offset(x: w * 0.52, y: h * 0.34)
                case .unified:
                    panel(width: w * 0.5, height: h * 0.62, header: true).offset(x: w * 0.44, y: h * 0.2)
                case .stacked:
                    toolbar(width: w * 0.34).offset(x: w * 0.5, y: h * 0.12)
                    panel(width: w * 0.44, height: h * 0.56, header: false).offset(x: w * 0.45, y: h * 0.12 + 9)
                case .docked:
                    panel(width: w * 0.3, height: h - 8, header: true).offset(x: w * 0.7 - 4, y: 4)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
    }

    private func toolbar(width: CGFloat) -> some View {
        Capsule(style: .continuous)
            .fill(.ultraThickMaterial)
            .overlay(Capsule(style: .continuous).fill(accent.opacity(0.18)))
            .overlay(
                HStack(spacing: 2.5) {
                    Circle().fill(Color.red.opacity(0.8)).frame(width: 2.5, height: 2.5)
                    ForEach(0..<3, id: \.self) { _ in Capsule().fill(Color.primary.opacity(0.35)).frame(width: 4, height: 1.5) }
                }
            )
            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
            .frame(width: width, height: 7)
    }

    private func panel(width: CGFloat, height: CGFloat, header: Bool) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(.ultraThickMaterial)
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(accent.opacity(0.16)))
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 2) {
                        if header {
                            Circle().fill(Color.red.opacity(0.8)).frame(width: 2.5, height: 2.5)
                            Capsule().fill(Color.primary.opacity(0.3)).frame(width: 5, height: 1.5)
                        }
                        Spacer(minLength: 0)
                        Capsule().fill(Color.primary.opacity(0.22)).frame(width: 9, height: 3)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 4)
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 0.5)
                    ForEach([0.85, 0.7, 0.78, 0.5], id: \.self) { fraction in
                        Capsule().fill(Color.primary.opacity(0.28)).frame(width: max(0, (width - 8) * fraction), height: 1.5)
                    }
                }
                .padding(4)
            }
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
            .frame(width: width, height: height)
            .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
    }
}
