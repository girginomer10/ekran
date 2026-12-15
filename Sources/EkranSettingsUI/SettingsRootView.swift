import SwiftUI
import EkranCore

/// Root of the settings window: a System Settings–style sidebar of `SettingsTab`s and the selected pane.
/// Hosted by the app in an NSWindow (900×620, min 760×520) with AppState.shared / SettingsStore.shared
/// injected as environment objects.
public struct SettingsRootView: View {
    @ObservedObject private var state = AppState.shared

    public init() {}

    public var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: tabSelection) {
                ForEach(SettingsTab.allCases) { tab in
                    Label {
                        Text(tab.title)
                    } icon: {
                        SidebarIcon(symbol: tab.symbolName, color: tab.tint)
                    }
                    .tag(tab)
                }
            }
            .listStyle(.sidebar)
            // The column width alone is not honored when hosted by NSHostingController; the content minimum is.
            .frame(minWidth: 200, idealWidth: 210)
            .navigationSplitViewColumnWidth(min: 200, ideal: 210, max: 260)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            SettingsDetailView(tab: state.settingsTab)
                .navigationTitle(state.settingsTab.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) { ToastBanner() }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 760, idealWidth: 900, maxWidth: .infinity, minHeight: 520, idealHeight: 620, maxHeight: .infinity)
    }

    private var tabSelection: Binding<SettingsTab?> {
        Binding(
            get: { state.settingsTab },
            set: { newValue in
                guard let newValue, newValue != state.settingsTab else { return }
                state.settingsTab = newValue
            }
        )
    }
}

/// The pane for a tab.
private struct SettingsDetailView: View {
    let tab: SettingsTab

    var body: some View {
        switch tab {
        case .general: GeneralPane()
        case .displays: DisplaysPane()
        case .brightness: BrightnessPane()
        case .virtualScreens: VirtualScreensPane()
        case .pip: PIPPane()
        case .keyboard: KeyboardPane()
        case .presets: PresetsRulesPane()
        case .advanced: AdvancedPane()
        case .about: AboutPane()
        }
    }
}

extension SettingsTab {
    /// Sidebar icon colour.
    var tint: Color {
        switch self {
        case .general: return .gray
        case .displays: return .blue
        case .brightness: return .orange
        case .virtualScreens: return .purple
        case .pip: return .teal
        case .keyboard: return .indigo
        case .presets: return .green
        case .advanced: return Color(white: 0.4)
        case .about: return .cyan
        }
    }
}

/// Shows AppState toasts (errors and confirmations) at the bottom of the settings window for a few seconds.
private struct ToastBanner: View {
    @ObservedObject private var state = AppState.shared
    @State private var visible: ToastMessage?

    var body: some View {
        ZStack {
            if let toast = visible {
                HStack(spacing: 8) {
                    Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(toast.isError ? Color.orange : Color.green)
                    Text(toast.text)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { visible = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                .padding(.bottom, 16)
                .padding(.horizontal, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: state.toast) { _, toast in
            guard let toast, Date().timeIntervalSince(toast.date) < 5 else { return }
            withAnimation(.spring(duration: 0.3)) { visible = toast }
        }
        .task(id: visible?.id) {
            guard let current = visible else { return }
            try? await Task.sleep(for: .seconds(current.isError ? 6 : 3.5))
            guard !Task.isCancelled, visible?.id == current.id else { return }
            withAnimation(.easeOut(duration: 0.25)) { visible = nil }
        }
    }
}
