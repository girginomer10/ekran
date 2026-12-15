import AppKit
import EkranCore

// Media keys, main-thread side.
//
// The event tap lives on its own thread (EventTap) and decides there, through a MediaKeyRouter, from the immutable
// MediaKeyRouting snapshot built here whenever one of its inputs changes. The brightness / volume work it decides on
// comes back here asynchronously (perform(_:)), so the tap callback never waits for the main thread, and nothing on
// the tap thread touches AppState, SettingsStore, NSScreen, NSWorkspace or Services.
//
// Work arrives through the main RUN LOOP in common modes (MainRunLoop), not the main dispatch queue: key presses are
// acted on while a menu or a modal panel is open, and never wait behind a main-queue block.

extension KeyboardService {
    /// After macOS handled a brightness press on a display approaching the XDR range, wait this long (for macOS to
    /// apply it) before asking the brightness service to re-read the level.
    static let nativeRefreshDelay: TimeInterval = 0.3

    // MARK: - Router

    /// A router for a new tap; its press state starts empty. Its callbacks run on the tap thread and only hop to main.
    func makeRouter() -> MediaKeyRouter {
        MediaKeyRouter(store: routing,
                       perform: { [weak self] action in
                           Self.onMain { self?.perform(action) }
                       },
                       passedApproachingXDR: { [weak self] ids in
                           Self.onMain { self?.refreshNativeLevelsSoon(ids) }
                       },
                       passedBrightness: { [weak self] in
                           Self.onMain { self?.brightnessPassedToSystem() }
                       },
                       shortcutTyped: { [weak self] in
                           Self.onMain { self?.shortcutTyped() }
                       })
    }

    /// Runs `block` later on the main thread, from the main run loop in common modes. Callable from any thread (the
    /// tap thread included); never runs `block` inline.
    private static func onMain(_ block: @escaping () -> Void) {
        MainRunLoop.perform(inModes: [.common], block)
    }

    // MARK: - Routing snapshot

    /// Rebuilds the snapshot on the next main run loop pass (coalesced).
    func scheduleRoutingUpdate() {
        guard isStarted, !routingUpdateScheduled else { return }
        routingUpdateScheduled = true
        Self.onMain { [weak self] in
            guard let self else { return }
            self.routingUpdateScheduled = false
            self.updateRouting()
        }
    }

    /// Rebuilds the snapshot now from the current AppState and settings.
    func updateRouting() {
        guard isStarted else { return }
        routing.update(makeRouting())
    }

    private func makeRouting() -> MediaKeyRouting {
        let state = AppState.shared
        let settings = SettingsStore.shared.settings

        var displays: [DisplayID: MediaKeyRouting.Display] = [:]
        var keyTargets: [DisplayID: DisplayID] = [:]
        for info in state.displays {
            let control = state.control(info.id)
            displays[info.id] = MediaKeyRouting.Display(
                backend: control.backend,
                canControlBrightness: control.canControlBrightness,
                supportsXDR: control.supportsXDR,
                xdrBoost: control.xdrBoost,
                brightness: control.brightness,
                xdrAllowed: settings.displays[info.key]?.xdrAllowed ?? true,
                isBlackedOut: state.blackedOut.contains(info.id))
            keyTargets[info.id] = Self.keyTarget(for: info, in: state)
        }

        // Same set as Services.keyTargetDisplays() for "all displays": every independently adjusted physical display
        // (HiDPI-mirrored panels included, HiDPI helpers and regular mirrors left out).
        var allDisplays: [DisplayID] = []
        for info in state.visibleDisplays where state.isIndependent(info) {
            let id = keyTargets[info.id] ?? info.id
            if !allDisplays.contains(id) { allDisplays.append(id) }
        }
        let mainDisplay = state.displays.first(where: \.isMain).map { keyTargets[$0.id] ?? $0.id }
        let focusedWindowDisplay = focusTracker.display.map { keyTargets[$0] ?? $0 }

        return MediaKeyRouting(keyboard: settings.keyboard,
                               xdrInUnifiedRange: settings.brightness.xdrInUnifiedRange,
                               hasBrightnessService: Services.brightness != nil,
                               displays: displays,
                               keyTargets: keyTargets,
                               mainDisplay: mainDisplay,
                               allDisplays: allDisplays,
                               focusedWindowDisplay: focusedWindowDisplay,
                               volumeTarget: volumeKeyTarget(state: state, settings: settings))
    }

    /// The display that takes the brightness keys while the cursor (or the focused window) is on `info`: a HiDPI
    /// helper → the physical panel it serves; a regular mirror → its master, which is adjusted instead (as with
    /// Services.keyTargetDisplays(), where the screen under the cursor is always the mirror set's master).
    private static func keyTarget(for info: DisplayInfo, in state: AppState) -> DisplayID {
        let physical = state.physicalDisplay(for: info.id)
        if physical != info.id { return physical }
        if let master = info.mirrorMaster, !state.isIndependent(info) {
            return state.physicalDisplay(for: master)
        }
        return info.id
    }

    /// The display whose DDC volume the volume keys should drive, or nil to leave the keys to macOS.
    /// Only when the default output is HDMI / DisplayPort audio: the display whose name (or alias) matches the
    /// audio device; if no display matches by name and exactly one display offers DDC volume, that one.
    private func volumeKeyTarget(state: AppState, settings: AppSettings) -> DisplayID? {
        guard settings.keyboard.mediaKeysEnabled, settings.keyboard.volumeKeysControlDisplays,
              let device = audioOutput.current, device.isDisplayAudio
        else { return nil }
        let candidates = state.displays.filter { $0.kind != .virtual }

        var matches: [(id: DisplayID, score: Int)] = []
        for display in candidates {
            var names = [display.name]
            if let alias = settings.displays[display.key]?.alias, !alias.isEmpty { names.append(alias) }
            let score = names.map { AudioOutputMonitor.matchScore(deviceName: device.name, displayName: $0) }.max() ?? 0
            if score > 0 { matches.append((display.id, score)) }
        }
        if !matches.isEmpty {
            // The sound goes to a known display: use it only if it actually offers DDC volume.
            return matches
                .filter { state.control($0.id).volume != nil }
                .max { $0.score < $1.score }?
                .id
        }
        let withVolume = candidates.filter { state.control($0.id).volume != nil }
        return withVolume.count == 1 ? withVolume[0].id : nil
    }

    // MARK: - Actions

    /// Performs what the tap decided (main thread). Displays that went away since the key-down are skipped.
    func perform(_ action: MediaKeyAction) {
        guard isStarted else { return }
        let state = AppState.shared
        switch action.target {
        case .brightness(let decided, let followsFocus):
            let ids = followsFocus ? focusedWindowTargets(decided: decided, isRepeat: action.isRepeat) : decided
            for id in ids where state.display(id) != nil {
                Self.stepBrightness(action.key.direction, fine: action.fine, on: id)
            }
        case .volume(let id):
            guard state.display(id) != nil else { return }
            Self.applyVolumeKey(action.key, fine: action.fine, on: id)
        }
    }

    /// The displays a brightness press following the focused window acts on. The tap chose `decided` from its
    /// snapshot, which can predate a focus change nothing has reported yet (⌘` a moment ago, an app that posts no
    /// Accessibility notifications), so the key-down looks again here with the tap's rule — the display of the focused
    /// window as a key target, else the one under the cursor — and the auto-repeats of that press reuse the answer.
    /// The look also refreshes the snapshot for the next press.
    private func focusedWindowTargets(decided: [DisplayID], isRepeat: Bool) -> [DisplayID] {
        if isRepeat, let press = focusedPress, press.decided == decided { return press.targets }
        let state = AppState.shared
        let current = focusTracker.updateNow() ?? DisplayGeometry.displayUnderMouse()
        var targets: [DisplayID] = []
        if let info = state.display(current) {
            let id = Self.keyTarget(for: info, in: state)
            // Same filters as the tap: a blacked-out display never takes the keys, and a display whose brightness
            // cannot be controlled is skipped (the tap would have left such a press to macOS; this one is already
            // swallowed, so it does nothing).
            if !state.blackedOut.contains(id), Services.brightness?.canControlBrightness(for: id) == true {
                targets = [id]
            }
        }
        focusedPress = (decided, targets)
        return targets
    }

    /// A brightness press went to macOS while the keys follow the focused window. A stale snapshot sent it to the
    /// wrong display, and nothing else would correct the snapshot (macOS handled the key): look again now.
    func brightnessPassedToSystem() {
        guard isStarted else { return }
        focusTracker.setNeedsUpdate(after: 0)
    }

    /// The tap saw a shortcut (⌘, ⌃ or ⌥ + key) while the brightness keys follow the focused window: it may have
    /// moved the focus. The app has not handled the key yet, so look a little later.
    func shortcutTyped() {
        guard isStarted else { return }
        focusTracker.focusMayHaveChanged(after: FocusedWindowTracker.shortcutDelay)
    }

    /// macOS handled a brightness press on native displays that continue into the XDR range at full brightness: have
    /// the brightness service re-read their level shortly (on its own I/O queue; no backend re-detection), so the
    /// snapshot — and with it the next press — sees the new level without waiting for the periodic poll.
    func refreshNativeLevelsSoon(_ ids: [DisplayID]) {
        guard isStarted else { return }
        pendingNativeRefresh.formUnion(ids)
        guard !nativeRefreshScheduled else { return }
        nativeRefreshScheduled = true
        MainRunLoop.schedule(after: Self.nativeRefreshDelay, inModes: [.common]) { [weak self] in
            guard let self else { return }
            self.nativeRefreshScheduled = false
            let ids = self.pendingNativeRefresh
            self.pendingNativeRefresh.removeAll()
            guard self.isStarted, let brightness = Services.brightness else { return }
            for id in ids where AppState.shared.display(id) != nil {
                brightness.rereadNativeLevel(for: id)
            }
        }
    }

    private static func stepBrightness(_ direction: Int, fine: Bool, on id: DisplayID) {
        guard let brightness = Services.brightness else { return }
        let level = brightness.step(direction, fine: fine, for: id)
        // Unified level: 0...1 brightness, 1...2 XDR boost range.
        if level > 1.0001 {
            Services.osd?.show(.xdr, value: min(1, level - 1), on: id)
        } else {
            Services.osd?.show(.brightness, value: min(max(level, 0), 1), on: id)
        }
    }

    private static func applyVolumeKey(_ key: MediaKey, fine: Bool, on id: DisplayID) {
        guard let brightness = Services.brightness else { return }
        let control = AppState.shared.control(id)
        switch key {
        case .mute:
            let mute = !(control.isMuted ?? false)
            brightness.setMuted(mute, for: id)
            if mute {
                Services.osd?.show(.muted, value: 0, on: id)
            } else {
                Services.osd?.show(.volume, value: control.volume ?? 0, on: id)
            }
        case .volumeUp, .volumeDown:
            // Like macOS: changing the volume unmutes.
            if control.isMuted == true { brightness.setMuted(false, for: id) }
            if let volume = brightness.stepVolume(key.direction, fine: fine, for: id) {
                Services.osd?.show(.volume, value: min(max(volume, 0), 1), on: id)
            }
        case .brightnessUp, .brightnessDown:
            break
        }
    }
}
