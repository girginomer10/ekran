import SwiftUI
import EkranCore

// MARK: - Header

struct MenuHeader: View {
    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        HStack(spacing: 9) {
            AppGlyph(symbol: SettingsStore.shared.settings.general.menuBarIcon.symbolName)
            VStack(alignment: .leading, spacing: 0) {
                Text(EkranApp.name)
                    .font(.system(size: 13, weight: .semibold))
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            IconButton(symbol: "viewfinder", help: "Identify displays") {
                MenuActions.identifyDisplays()
            }
            IconButton(symbol: "gearshape", help: "Settings") {
                MenuActions.openSettings()
            }
            IconButton(symbol: "power", help: "Quit \(EkranApp.name)") {
                MenuActions.quit()
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    /// "2 displays · 1 virtual · 1 disconnected"
    private var summary: String {
        let displays = state.visibleDisplays
        let physical = displays.filter { !$0.isVirtual && !$0.isOwnVirtual }.count
        let virtual = displays.count - physical
        var parts: [String] = [physical == 1 ? "1 display" : "\(physical) displays"]
        if virtual > 0 { parts.append("\(virtual) virtual") }
        if !state.disconnectedDisplays.isEmpty { parts.append("\(state.disconnectedDisplays.count) disconnected") }
        return parts.joined(separator: " · ")
    }
}

/// App mark: the menu bar symbol on an accent tile.
struct AppGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor.gradient)
            }
            .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
            .accessibilityHidden(true)
    }
}

// MARK: - Footer

struct MenuFooter: View {
    var body: some View {
        HStack(spacing: 4) {
            FooterButton(title: "Settings…", symbol: "gearshape", shortcut: "⌘,") {
                MenuActions.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
            Spacer(minLength: 8)
            FooterButton(title: "Quit \(EkranApp.name)", symbol: "power", shortcut: "⌘Q") {
                MenuActions.quit()
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }
}

private struct FooterButton: View {
    let title: String
    let symbol: String
    let shortcut: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.callout)
                Text(shortcut)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(MenuPalette.hover)
                    .opacity(isHovering ? 1 : 0)
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .accessibilityLabel(title)
    }
}

// MARK: - Toast

/// AppState.toast as a dismissible banner. Hides itself after ~5 s (kept while hovered).
struct ToastBanner: View {
    let toast: ToastMessage

    @State private var isHovering = false

    private static let visibleDuration: Duration = .seconds(5)

    var body: some View {
        let tint: Color = toast.isError ? .red : .accentColor
        NoticeBanner(symbol: toast.isError ? "exclamationmark.triangle.fill" : "info.circle.fill",
                     tint: tint, message: toast.text) {
            IconButton(symbol: "xmark", help: "Dismiss", size: 20, symbolSize: 9.5) {
                dismiss()
            }
        }
        .textSelection(.enabled)
        .help(toast.text)
        .onHover { isHovering = $0 }
        .task(id: toast.id) {
            do {
                try await Task.sleep(for: Self.visibleDuration)
                while isHovering {
                    try await Task.sleep(for: .milliseconds(400))
                }
            } catch {
                return  // Cancelled: a newer toast replaced this one or the banner went away.
            }
            dismiss()
        }
        // Keep the message and the Dismiss button as separate elements inside one labelled group.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(toast.isError ? "Error" : "Notice")
    }

    private func dismiss() {
        let id = toast.id
        AppState.shared.mutate { state in
            if state.toast?.id == id { state.toast = nil }
        }
    }
}

// MARK: - Accessibility permission

struct AccessibilityBanner: View {
    var body: some View {
        NoticeBanner(symbol: "keyboard", tint: .accentColor,
                     message: "Allow Accessibility to control brightness with the keyboard") {
            Button("Allow…") { MenuActions.requestAccessibility() }
                .buttonStyle(PillButtonStyle(prominent: true))
                .help("Opens the macOS Accessibility prompt for Ekran")
        }
    }
}
