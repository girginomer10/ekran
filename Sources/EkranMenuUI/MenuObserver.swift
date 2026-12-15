import SwiftUI
import Combine
import EkranCore

/// Change feed for the popover that skips high-frequency updates.
///
/// `AppState.controls` and the `DisplaySettings.saved*` values change many times per second while a
/// slider is dragged or a brightness key is held. Views that show structure (names, modes, menus,
/// sections) observe this object instead of AppState / SettingsStore and read the singletons directly,
/// so they are not re-evaluated on every brightness tick. Only the live control rows (sliders, quick
/// toggles) observe AppState itself.
///
/// Like `@Published`, every feed fires on will-change; SwiftUI re-reads the new values afterwards.
final class MenuObserver: ObservableObject {
    static let shared = MenuObserver()

    let objectWillChange = ObservableObjectPublisher()
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let state = AppState.shared
        let store = SettingsStore.shared
        let feeds: [AnyPublisher<Void, Never>] = [
            state.$displays.map { _ in () }.eraseToAnyPublisher(),
            state.$disconnectedDisplays.map { _ in () }.eraseToAnyPublisher(),
            state.$sidecarDevices.map { _ in () }.eraseToAnyPublisher(),
            state.$connectedVirtualScreens.map { _ in () }.eraseToAnyPublisher(),
            state.$hiDPIMirrors.map { _ in () }.eraseToAnyPublisher(),
            state.$pendingHiDPISetups.map { _ in () }.eraseToAnyPublisher(),
            state.$blackedOut.map { _ in () }.eraseToAnyPublisher(),
            state.$streamSessions.map { _ in () }.eraseToAnyPublisher(),
            state.$pendingModeChanges.map { _ in () }.eraseToAnyPublisher(),
            state.$permissions.map { _ in () }.eraseToAnyPublisher(),
            state.$toast.map { _ in () }.eraseToAnyPublisher(),
            // Only which controls exist, not their live values.
            state.$controls.map(ControlCapabilities.map(from:)).removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            store.$settings.map(MenuSettingsSnapshot.init).removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(feeds)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }
}

/// Which controls a display offers (stable while values change).
struct ControlCapabilities: Equatable {
    var backend: BrightnessBackend
    /// DisplayControlState.canControlBrightness: a backend is resolved, or it is still being discovered.
    var canControlBrightness: Bool
    var hasContrast: Bool
    var hasVolume: Bool
    var hasInputSource: Bool

    init(_ control: DisplayControlState) {
        backend = control.backend
        canControlBrightness = control.canControlBrightness
        hasContrast = control.contrast != nil
        hasVolume = control.volume != nil
        hasInputSource = control.supportsDDC && control.inputSource != nil
    }

    /// Also true while the backend is still being discovered (an external display waiting for DDC): the slider shows
    /// the published level, and a value set meanwhile is applied once the backend is known.
    var hasBrightness: Bool { canControlBrightness }
    var hasExtras: Bool { hasContrast || hasVolume || hasInputSource }

    static func map(from controls: [DisplayID: DisplayControlState]) -> [DisplayID: ControlCapabilities] {
        controls.mapValues(ControlCapabilities.init)
    }
}

/// AppSettings without the values services rewrite continuously (last brightness/contrast/volume).
private struct MenuSettingsSnapshot: Equatable {
    let settings: AppSettings

    init(_ settings: AppSettings) {
        var copy = settings
        for key in copy.displays.keys {
            copy.displays[key]?.savedBrightness = nil
            copy.displays[key]?.savedContrast = nil
            copy.displays[key]?.savedVolume = nil
        }
        self.settings = copy
    }
}
