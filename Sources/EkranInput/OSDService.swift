import AppKit
import SwiftUI
import Combine
import EkranCore
import EkranPrivate

/// On-screen display for brightness / volume / contrast / XDR levels and short text messages.
///
/// Styles (OSDSettings.style):
///  • custom — Ekran's own HUD: one reusable panel per display, positioned per OSDSettings.position;
///  • native — the macOS OSD (OSDManager) for brightness / volume / mute, Ekran's HUD for everything else;
///  • none   — no level HUD (text messages are still shown: they carry errors and confirmations).
///
/// Every entry point may be called from any thread; work happens on the main thread.
public final class OSDService: OSDServicing {
    public init() {}

    // MARK: - OSDServicing

    public func start() {
        MainThread.run { [weak self] in self?.startOnMain() }
    }

    public func stop() {
        MainThread.sync { self.stopOnMain() }
    }

    public func show(_ kind: OSDKind, value: Double, on id: DisplayID) {
        let clamped = value.isFinite ? min(max(value, 0), 1) : 0
        MainThread.run { [weak self] in self?.showLevel(kind, value: clamped, on: id) }
    }

    public func showText(_ text: String, symbol: String?, on id: DisplayID) {
        MainThread.run { [weak self] in self?.showMessage(text, symbol: symbol, on: id) }
    }

    // MARK: - State (main thread only)

    /// HUD panels keyed by the display that hosts them (the mirror master for mirrored displays).
    private var panels: [DisplayID: OSDPanelController] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var isStarted = false
    private var isStopped = false
    private var symbolValidity: [String: Bool] = [:]
    private var nativeOSDAvailable: Bool?
    private var measuringController: NSHostingController<OSDMessageView>?

    private static let minimumTextDuration: TimeInterval = 2.5
    private static let maximumTextDuration: TimeInterval = 8

    // MARK: - Lifecycle

    private func startOnMain() {
        guard !isStarted else { return }
        isStarted = true
        isStopped = false

        AppEvents.shared.displaysChanged
            .sink { [weak self] change in self?.displaysChanged(change) }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.pruneAndReposition() }
            .store(in: &cancellables)

        SettingsStore.shared.$settings
            .map(\.osd)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] osd in self?.settingsChanged(osd) }
            .store(in: &cancellables)

        let style = SettingsStore.shared.settings.osd.style
        Log.info("input", "OSD service started (style: \(style.rawValue), native OSD \(isNativeOSDAvailable ? "available" : "unavailable"))")
    }

    private func stopOnMain() {
        isStopped = true
        isStarted = false
        cancellables.removeAll()
        for controller in panels.values { controller.close() }
        panels.removeAll()
        measuringController = nil
        Log.info("input", "OSD service stopped")
    }

    private func displaysChanged(_ change: DisplayChange) {
        for display in change.removed {
            panels.removeValue(forKey: display.id)?.close()
        }
        pruneAndReposition()
    }

    /// Drops panels of screens that went away and keeps visible HUDs on their (possibly moved) screen.
    private func pruneAndReposition() {
        let screens = Dictionary(NSScreen.screens.compactMap { screen in screen.displayID.map { ($0, screen) } },
                                 uniquingKeysWith: { first, _ in first })
        for (id, controller) in panels {
            if let screen = screens[id] {
                controller.reposition(in: screen.visibleFrame)
            } else {
                controller.close()
                panels[id] = nil
            }
        }
    }

    private func settingsChanged(_ osd: OSDSettings) {
        // Switching the HUD off removes level HUDs right away (text messages stay). Other changes apply to the
        // next presentation, so a preview the settings UI shows right after a change isn't hidden.
        guard osd.style == .none else { return }
        for controller in panels.values where controller.isShowingLevel && controller.isVisible {
            controller.hide()
        }
    }

    // MARK: - Levels

    private func showLevel(_ kind: OSDKind, value: Double, on id: DisplayID) {
        guard !isStopped else { return }
        let settings = SettingsStore.shared.settings.osd
        switch settings.style {
        case .none:
            return
        case .native:
            if showNative(kind, value: value, on: id, duration: settings.duration) { return }
        case .custom:
            break
        }
        var content = OSDContentBuilder.level(kind, value: value, maxXDRBoost: AppState.shared.control(id).maxXDRBoost)
        if !isValidSymbol(content.symbol) { content.symbol = "slider.horizontal.3" }
        present(.level(content), on: id, settings: settings, duration: settings.duration)
    }

    /// macOS OSD for brightness / volume / mute. Returns false when not applicable (caller falls back to the HUD).
    private func showNative(_ kind: OSDKind, value: Double, on id: DisplayID, duration: Double) -> Bool {
        let image: Int64
        let filled: UInt32
        switch kind {
        case .brightness:
            image = 1
            filled = UInt32((value * 16).rounded())
        case .volume:
            image = 3
            filled = UInt32((value * 16).rounded())
        case .muted:
            image = 4
            filled = 0
        default:
            return false
        }
        guard isNativeOSDAvailable else { return false }
        // Mirrored displays have no screen of their own: address the mirror master, whose content they show.
        let hostID = host(for: id).id
        // Never stack Ekran's HUD with the system one on the same display.
        if let controller = panels[hostID], controller.isShowingLevel { controller.hide() }
        let fadeMilliseconds = UInt32((min(max(duration, 0.3), 10) * 1000).rounded())
        EKOSDShowImage(hostID, image, min(filled, 16), 16, false, fadeMilliseconds)
        return true
    }

    private var isNativeOSDAvailable: Bool {
        if let cached = nativeOSDAvailable { return cached }
        let available = EKOSDAvailable()
        nativeOSDAvailable = available
        return available
    }

    // MARK: - Text

    private func showMessage(_ text: String, symbol: String?, on id: DisplayID) {
        guard !isStopped else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let settings = SettingsStore.shared.settings.osd
        let validSymbol = symbol.flatMap { isValidSymbol($0) ? $0 : nil }
        let content = OSDMessageContent(symbol: validSymbol, text: trimmed)
        // Long enough to read: at least 2.5 s, longer for long messages.
        let readingTime = 1.2 + Double(trimmed.count) / 18
        let duration = max(settings.duration, Self.minimumTextDuration, min(Self.maximumTextDuration, readingTime))
        present(.message(content), on: id, settings: settings, duration: duration)
        announce(trimmed)
    }

    /// Lets VoiceOver users hear messages that are only shown visually.
    private func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: - Presentation

    private func present(_ content: OSDContent, on id: DisplayID, settings: OSDSettings, duration: TimeInterval) {
        let target = host(for: id)
        let scale = CGFloat(min(max(settings.scale, OSDMetrics.scaleRange.lowerBound), OSDMetrics.scaleRange.upperBound))
        let size: CGSize
        let cornerRadius: CGFloat
        switch content {
        case .empty:
            return
        case .level:
            size = CGSize(width: OSDMetrics.levelSize.width * scale, height: OSDMetrics.levelSize.height * scale)
            cornerRadius = size.height / 2
        case .message(let message):
            size = measure(message, scale: scale, screenHeight: target.visibleFrame.height)
            cornerRadius = min(size.height / 2, OSDMetrics.messageMaxCornerRadius * scale)
        }

        let controller: OSDPanelController
        if let existing = panels[target.id] {
            controller = existing
        } else {
            controller = OSDPanelController(hostID: target.id)
            panels[target.id] = controller
        }
        controller.present(content, size: size, cornerRadius: cornerRadius, scale: scale,
                           in: target.visibleFrame, position: settings.position,
                           duration: min(max(duration, 0.3), 30))
    }

    /// Size of a message HUD: wraps at ~460 pt (× scale), grows vertically.
    private func measure(_ message: OSDMessageContent, scale: CGFloat, screenHeight: CGFloat) -> CGSize {
        let maxWidth = OSDMetrics.messageMaxWidth * scale
        let view = OSDMessageView(content: message, scale: scale)
        let controller: NSHostingController<OSDMessageView>
        if let existing = measuringController {
            existing.rootView = view
            controller = existing
        } else {
            controller = NSHostingController(rootView: view)
            measuringController = controller
        }
        let fitted = controller.sizeThatFits(in: CGSize(width: maxWidth, height: 10_000))
        let width = min(maxWidth, max(OSDMetrics.messageMinWidth * scale, fitted.width.rounded(.up)))
        let height = min(max(OSDMetrics.messageMinHeight * scale, fitted.height.rounded(.up)), max(64, screenHeight * 0.6))
        return CGSize(width: width, height: height)
    }

    /// The display whose screen shows the HUD for `id`, and that screen's visible frame (AppKit coordinates).
    private func host(for id: DisplayID) -> (id: DisplayID, visibleFrame: NSRect) {
        if let screen = NSScreen.screen(for: id) {
            return (id, screen.visibleFrame)
        }
        // Mirrored displays (including HiDPI-mirrored panels) have no NSScreen of their own: use the mirror
        // master, whose content they show.
        let master = CGDisplayMirrorsDisplay(id)
        if master != kCGNullDirectDisplay, let screen = NSScreen.screen(for: master) {
            return (master, screen.visibleFrame)
        }
        if let helper = AppState.shared.hiDPIMirrors[id], let screen = NSScreen.screen(for: helper) {
            return (helper, screen.visibleFrame)
        }
        if CGDisplayIsActive(id) != 0 {
            return (id, DisplayGeometry.appKitFrame(of: id))
        }
        if let screen = NSScreen.underMouse ?? NSScreen.main ?? NSScreen.screens.first, let screenID = screen.displayID {
            return (screenID, screen.visibleFrame)
        }
        return (id, DisplayGeometry.appKitFrame(of: CGMainDisplayID()))
    }

    private func isValidSymbol(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        if let known = symbolValidity[name] { return known }
        let valid = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        symbolValidity[name] = valid
        if !valid { Log.warning("input", "Unknown SF Symbol \"\(name)\" requested for the OSD") }
        return valid
    }
}
