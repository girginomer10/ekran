import SwiftUI
import EkranCore

/// One-click feature toggles for a display. Unsupported features stay visible but dimmed, with a
/// tooltip that explains why they are unavailable.
///
/// The row follows structural changes only (MenuObserver); the XDR chip, which shows a live value, observes
/// AppState itself. That keeps the service queries behind the other chips (e.g. the blackout rule) off the
/// path of every brightness tick.
struct QuickToggleRow: View {
    let info: DisplayInfo

    @ObservedObject private var observer = MenuObserver.shared
    private var state: AppState { .shared }

    var body: some View {
        HStack(spacing: 6) {
            hiDPIChip
            XDRChip(info: info)
            pipChip
            hdrChip
            blackoutChip
        }
    }

    // MARK: Chips

    private var hiDPIChip: some View {
        let active = state.hiDPIMirrors[info.id] != nil || state.pendingHiDPISetups.contains(info.id)
        let reason: String? = {
            if info.isBuiltIn { return "Built-in displays are already HiDPI (Retina)." }
            if info.isVirtual || info.isOwnVirtual { return "Virtual screens get HiDPI modes from their own settings." }
            if Services.virtualScreens?.isSupported != true { return "HiDPI mirroring needs virtual screen support, which this Mac does not offer." }
            if !active && info.mirrorMaster != nil { return "Stop mirroring this display before enabling HiDPI." }
            return nil
        }()
        return ToggleChip(
            title: "HiDPI",
            symbol: MenuSymbol.hiDPI,
            isOn: active,
            unavailableReason: reason,
            help: active ? "Turn off HiDPI (Retina) rendering" : "Render this display in HiDPI (Retina) for sharper text"
        ) {
            MenuActions.setHiDPI(!active, for: info)
        }
    }

    private var pipChip: some View {
        let active = DisplayRules.pipSession(for: info, state: state) != nil
        let reason: String? = Services.stream == nil ? "Picture in Picture is not available right now." : nil
        return ToggleChip(
            title: "PIP",
            symbol: active ? "pip.exit" : "pip",
            isOn: active,
            unavailableReason: reason,
            help: active ? "Close the Picture in Picture window" : "Show this display in a floating Picture in Picture window"
        ) {
            MenuActions.togglePIP(info)
        }
    }

    private var hdrChip: some View {
        ToggleChip(
            title: "HDR",
            symbol: MenuSymbol.hdr,
            isOn: info.isHDREnabled,
            unavailableReason: info.supportsHDR ? nil : "This display does not support HDR.",
            help: info.isHDREnabled ? "Turn off High Dynamic Range" : "Turn on High Dynamic Range"
        ) {
            MenuActions.setHDR(!info.isHDREnabled, for: info)
        }
    }

    private var blackoutChip: some View {
        let active = state.blackedOut.contains(info.id)
        return ToggleChip(
            title: "Blackout",
            symbol: "moon.fill",
            isOn: active,
            tint: Color(nsColor: .darkGray),
            unavailableReason: DisplayRules.blackoutBlockReason(for: info, state: state),
            help: DisplayRules.blackoutHelp(isActive: active)
        ) {
            MenuActions.setBlackout(!active, for: info)
        }
    }
}

/// XDR brightness chip. Observes AppState directly because the boost factor is a live value.
private struct XDRChip: View {
    let info: DisplayInfo

    /// Live boost factor and headroom.
    @ObservedObject private var state = AppState.shared
    /// Per-display XDR permission.
    @ObservedObject private var observer = MenuObserver.shared
    private var store: SettingsStore { .shared }

    var body: some View {
        let control = state.control(info.id)
        let active = control.xdrBoost > 1.01
        let allowed = store.displaySettings(for: info.key).xdrAllowed
        let reason: String? = {
            if !control.supportsXDR { return "This display has no extra (EDR) brightness headroom for XDR." }
            if !allowed && !active { return "XDR brightness is turned off for this display in Settings › Displays." }
            return nil
        }()
        ToggleChip(
            title: "XDR",
            symbol: MenuSymbol.xdr,
            isOn: active,
            tint: MenuPalette.xdrHot,
            unavailableReason: reason,
            help: active ? "Turn off XDR brightness" : String(format: "Boost brightness up to %.1f× using the display's HDR headroom", control.maxXDRBoost)
        ) {
            MenuActions.setXDR(!active, for: info, maxBoost: control.maxXDRBoost)
        }
    }
}

/// Small square-ish toggle tile: icon over a caption, filled with the tint while active.
struct ToggleChip: View {
    let title: String
    let symbol: String
    let isOn: Bool
    var tint: Color = .accentColor
    /// Non-nil = the feature is unsupported; the chip is dimmed and the reason is shown as its tooltip.
    var unavailableReason: String?
    var help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        if let unavailableReason {
            // A plain view (not a disabled button) so the explanatory tooltip still appears on hover.
            chipBody(enabled: false)
                .help(unavailableReason)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue("Unavailable")
                .accessibilityHint(unavailableReason)
        } else {
            Button(action: action) {
                chipBody(enabled: true)
            }
            .buttonStyle(.plain)
            .help(help)
            .onHover { isHovering = $0 }
            .accessibilityLabel(title)
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityAddTraits(isOn ? .isSelected : [])
        }
    }

    private func chipBody(enabled: Bool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(height: 16)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(isOn ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isOn ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(Color.primary.opacity(isHovering ? 0.11 : 0.06)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(isOn ? 0 : 0.05), lineWidth: 0.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .opacity(enabled ? 1 : 0.38)
        .animation(.easeOut(duration: 0.15), value: isOn)
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

/// Display queries shared by the chips, the actions menu and the cards. The safety rules themselves are not
/// re-implemented here: disconnecting follows AppState.disconnectBlockReason(for:) and blackout follows
/// ColorServicing.blackoutBlockReason(for:), the same rules the services enforce.
enum DisplayRules {
    /// Why Blackout cannot be turned ON for `info` right now (nil = allowed). Turning an active blackout off is
    /// always allowed.
    static func blackoutBlockReason(for info: DisplayInfo, state: AppState) -> String? {
        if state.blackedOut.contains(info.id) { return nil }
        guard let color = Services.color else { return "Blackout is not available right now." }
        return color.blackoutBlockReason(for: info.id)
    }

    static func blackoutHelp(isActive: Bool) -> String {
        isActive ? "Show this display again" : "Turn the screen black without disconnecting it"
    }

    /// The live Picture in Picture window showing `info`, also while it is still connecting (isLive: the same rule as
    /// StreamServicing.togglePIP, so the chip and the menu item stop what the service would stop). Sessions record
    /// the canonical capture source (a mirrored or HiDPI-mirrored panel is captured through its master / helper), so
    /// `info` is canonicalized the same way AppState.session(forSource:) does it; window sessions and full-screen
    /// streams are ignored.
    static func pipSession(for info: DisplayInfo, state: AppState) -> StreamSessionInfo? {
        let source = state.captureSource(for: info.id)
        return state.streamSessions.first {
            $0.isPIP && $0.isLive && !$0.isWindowSession && $0.sourceDisplayID == source
        }
    }

    /// Live full-screen streams whose source is `info` (canonicalized like `pipSession(for:state:)`). A failed
    /// stream that is still listed with its error does not count, so choosing its target again starts a new one.
    static func streams(of info: DisplayInfo, state: AppState) -> [StreamSessionInfo] {
        let source = state.captureSource(for: info.id)
        return state.streamSessions.filter { !$0.isPIP && $0.isLive && !$0.isWindowSession && $0.sourceDisplayID == source }
    }

    /// True if a stream session covers `target` (the service may record the display it actually draws on,
    /// i.e. the capture source of a mirrored or HiDPI-mirrored panel).
    static func session(_ session: StreamSessionInfo, covers target: DisplayInfo, state: AppState) -> Bool {
        guard let covered = session.targetDisplayID else { return false }
        return covered == target.id || covered == state.captureSource(for: target.id)
    }

    /// The risky mode change of `info` that waits for "Keep / Revert". The display service keys it by the ID
    /// the mode was applied to: the HiDPI helper while HiDPI mirroring is active, otherwise the display itself.
    static func pendingModeChange(for info: DisplayInfo, state: AppState) -> PendingModeChange? {
        state.pendingModeChanges[state.modeTarget(for: info.id)] ?? state.pendingModeChanges[info.id]
    }

    /// The display `info` mirrors as the user sees it: nil for its own HiDPI helper (HiDPI mode is not
    /// "mirroring"), and the physical display when the master is another display's HiDPI helper.
    static func userMirrorMaster(of info: DisplayInfo, state: AppState) -> DisplayID? {
        guard let master = info.mirrorMaster else { return nil }
        if state.hiDPIMirrors[info.id] == master { return nil }
        if let physical = state.hiDPIMirrors.first(where: { $0.value == master })?.key { return physical }
        return master
    }
}
