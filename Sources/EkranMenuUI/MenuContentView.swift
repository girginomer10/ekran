import SwiftUI
import AppKit
import EkranCore

/// Root of the menu bar popover (hosted in an NSPopover by the app target).
///
/// Layout: a fixed header, a scrolling body capped to ~80% of the screen's visible height, and a fixed
/// footer. All features are reached through `Services.*`, `AppState` and `SettingsStore` only.
public struct MenuContentView: View {
    /// Measured height of the scrolling content (nil until the first layout pass).
    @State private var contentHeight: CGFloat?
    /// Visible height of the screen the popover is shown on.
    @State private var screenHeight: CGFloat = NSScreen.main?.visibleFrame.height ?? 900
    /// Bumped every time the popover opens so cached service data is re-queried.
    @State private var generation = 0

    /// Toasts older than this are dropped when the popover opens.
    private static let staleToastAge: TimeInterval = 60

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            MenuHeader()
            ScrollView(.vertical) {
                MenuBody(generation: generation)
                    .padding(.horizontal, MenuMetrics.horizontalPadding)
                    .padding(.top, 2)
                    .padding(.bottom, 12)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: MenuContentHeightKey.self, value: proxy.size.height)
                        }
                    }
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: scrollHeight)
            Divider()
                .opacity(0.6)
            MenuFooter()
        }
        .frame(width: MenuMetrics.width)
        .environment(\.locale, MenuFormat.uiLocale)
        .background {
            WindowObserver(onScreen: updateScreen, onShow: popoverDidShow)
        }
        .onPreferenceChange(MenuContentHeightKey.self) { height in
            if height > 0, abs((contentHeight ?? 0) - height) > 0.5 { contentHeight = height }
        }
        .onAppear(perform: popoverDidShow)
    }

    private var maximumScrollHeight: CGFloat {
        max(MenuMetrics.minimumScrollHeight, screenHeight * MenuMetrics.maximumScreenFraction - MenuMetrics.chromeHeight)
    }

    private var scrollHeight: CGFloat {
        min(contentHeight ?? min(480, maximumScrollHeight), maximumScrollHeight)
    }

    private func updateScreen(_ screen: NSScreen?) {
        let height = (screen ?? NSScreen.main)?.visibleFrame.height ?? screenHeight
        if abs(height - screenHeight) > 0.5 { screenHeight = height }
    }

    /// Refreshes data that is not pushed through AppState every time the popover opens.
    private func popoverDidShow() {
        MenuDataCache.shared.invalidateAll()
        generation &+= 1
        // A toast whose auto-hide never ran (it was posted while the popover was closed) is stale by now.
        if let toast = AppState.shared.toast, Date().timeIntervalSince(toast.date) > Self.staleToastAge {
            let id = toast.id
            AppState.shared.mutate { state in
                if state.toast?.id == id { state.toast = nil }
            }
        }
        if SettingsStore.shared.settings.general.menuShowsSidecar {
            Services.display?.refreshSidecarDevices()
        }
        Log.debug(MenuActions.logCategory, "Menu shown (generation \(generation))")
    }
}

private struct MenuContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Everything between the header and the footer.
private struct MenuBody: View {
    let generation: Int

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        let settings = SettingsStore.shared.settings
        let general = settings.general
        VStack(alignment: .leading, spacing: MenuMetrics.sectionSpacing) {
            if let toast = state.toast {
                ToastBanner(toast: toast)
                    .id(toast.id)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if settings.keyboard.mediaKeysEnabled && !state.permissions.accessibility {
                AccessibilityBanner()
                    .transition(.opacity)
            }
            DisplaysSection(generation: generation)
            DisconnectedSection(generation: generation)
            if general.menuShowsVirtualScreens && Services.virtualScreens?.isSupported == true {
                VirtualScreensSection()
            }
            if Services.stream != nil {
                PIPSection()
            }
            if general.menuShowsSidecar && !state.sidecarDevices.isEmpty {
                SidecarSection()
            }
            if general.menuShowsPresets {
                PresetsSection()
            }
        }
        .animation(.snappy(duration: 0.25), value: state.toast?.id)
        .animation(.snappy(duration: 0.25), value: state.disconnectedDisplays.count)
        .animation(.snappy(duration: 0.25), value: state.permissions)
    }
}
