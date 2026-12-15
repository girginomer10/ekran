import AppKit
import Combine
import CoreGraphics
import EkranCore

/// The floating "Keep this resolution?" HUDs of tentative mode changes, one per display.
///
/// Each panel goes to a screen shown by a lit real display (AppState.uiViewers) other than the changed display (or its
/// HiDPI helper or panel). Screens whose viewers all wait for their own confirmation come last (they may be black too);
/// among each group the screen under the mouse wins, then the menu bar screen, then the first. When no confirmed screen
/// exists — either only pending screens remain, or the panel had to fall back to the changed display — it takes the
/// keyboard focus, so a blind Esc reverts. Several panels on one screen are stacked. Panels follow screen, display,
/// blackout, HiDPI and pending-mode changes while they are shown.
/// `init` does no AppKit work; every other method must be called on the main thread.
final class ModeConfirmationPanels {
    struct Placement {
        var screen: NSScreen
        /// No confirmed screen can show the panel (it sits on the changed display or on another pending display, all of
        /// which may show no picture), so the panel must take the keyboard focus for a blind Esc.
        var isFallback: Bool
    }

    private var controllers: [DisplayID: ModeConfirmationPanelController] = [:]
    private var screenObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var layoutScheduled = false

    init() {}

    /// Shows the panel for `id`, or updates it when one is already shown (a newer tentative mode, a new deadline).
    func show(for id: DisplayID, mode: String, display: String, deadline: Date, onKeep: @escaping () -> Void,
              onRevert: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let controller: ModeConfirmationPanelController
        if let existing = controllers[id] {
            controller = existing
            controller.update(mode: mode, display: display, deadline: deadline)
        } else {
            controller = ModeConfirmationPanelController(mode: mode, display: display, deadline: deadline,
                                                         onKeep: onKeep, onRevert: onRevert)
            controllers[id] = controller
        }
        observeChanges()
        layout()
        controller.present()
    }

    func updateCountdown(for id: DisplayID, remaining: TimeInterval) {
        controllers[id]?.updateCountdown(remaining: remaining)
    }

    func close(for id: DisplayID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let controller = controllers.removeValue(forKey: id) else { return }
        let wasKey = controller.isKeyWindow
        controller.dismiss()
        if controllers.isEmpty { stopObservingChanges() } else { layout(restoreFocus: wasKey) }
    }

    func closeAll() {
        dispatchPrecondition(condition: .onQueue(.main))
        let all = controllers.values
        controllers.removeAll()
        all.forEach { $0.dismiss() }
        stopObservingChanges()
    }

    // MARK: Placement

    private func layout(restoreFocus: Bool = false) {
        var stacked: [DisplayID: Int] = [:]
        var visibleFallbacks: [ModeConfirmationPanelController] = []
        var newlyFocused: [ModeConfirmationPanelController] = []
        let pending = Set(controllers.keys).union(AppState.shared.pendingModeChanges.keys)
        for (id, controller) in controllers.sorted(by: { $0.key < $1.key }) {
            guard let placement = Self.placement(forConfirming: id, pending: pending) else { continue }
            let screenID = placement.screen.displayID ?? 0
            let index = stacked[screenID, default: 0]
            stacked[screenID] = index + 1
            let gainedFocus = controller.place(in: placement.screen.visibleFrame, stackIndex: index,
                                               takesFocus: placement.isFallback)
            if placement.isFallback && controller.isVisible {
                visibleFallbacks.append(controller)
                if gainedFocus { newlyFocused.append(controller) }
            }
        }
        // Grant key focus to at most one fallback panel: when a panel newly lost its confirmed screen, or when a key
        // fallback panel closed and another fallback panel remains. Never steal focus back once granted, and never
        // bounce key status between two fallback panels.
        guard !visibleFallbacks.contains(where: \.isKeyWindow) else { return }
        if let target = newlyFocused.first ?? (restoreFocus ? visibleFallbacks.first : nil) {
            target.focus()
        }
    }

    /// Where the panel of the changed display `id` goes. `pending`: displays with their own unconfirmed change.
    static func placement(forConfirming id: DisplayID, pending: Set<DisplayID>) -> Placement? {
        let state = AppState.shared
        let screens = NSScreen.screens
        // The changed display in each of its forms: itself, its physical panel (for a helper) and its HiDPI helper.
        let physicalChanged = state.physicalDisplay(for: id)
        var changed: Set<DisplayID> = [id, physicalChanged]
        if let helper = state.hiDPIMirrors[physicalChanged] { changed.insert(helper) }

        // Lit real displays other than `changed` that actually show `screen`. Excludes a virtual screen or third-party
        // dummy mirrored solely by the changed display (which may be black), while keeping it if another lit real
        // display mirrors it too.
        func otherViewers(_ screen: NSScreen) -> [DisplayID] {
            guard let screenID = screen.displayID else { return [] }
            let physical = state.physicalDisplay(for: screenID)
            if changed.contains(screenID) || changed.contains(physical) { return [] }
            return state.uiViewers(for: screenID).filter { !changed.contains($0) }
        }
        let candidates = screens.filter { !otherViewers($0).isEmpty }
        let unconfirmedKeys = state.unconfirmedModeKeys
        func isUnconfirmed(_ displayID: DisplayID) -> Bool {
            pending.contains(displayID) || (state.display(displayID).map { unconfirmedKeys.contains($0.key) } ?? false)
        }
        func waitsForConfirmation(_ screen: NSScreen) -> Bool {
            guard let screenID = screen.displayID else { return false }
            let viewers = otherViewers(screen)
            return isUnconfirmed(screenID) || viewers.allSatisfy { viewer in
                isUnconfirmed(viewer) || state.hiDPIMirrors[viewer].map(isUnconfirmed) == true
            }
        }
        // Group 1: at least one confirmed viewer can show the panel, so it stays non-key.
        // Group 2: every remaining screen also waits for confirmation (all displays may be black), so treat it as a
        // fallback and take keyboard focus for a blind Esc.
        for (group, isFallback) in [
            (candidates.filter { !waitsForConfirmation($0) }, false),
            (candidates.filter(waitsForConfirmation), true),
        ] {
            func pick(_ screen: NSScreen?) -> NSScreen? {
                guard let wanted = screen?.displayID else { return nil }
                return group.first { $0.displayID == wanted }
            }
            if let screen = pick(NSScreen.underMouse) ?? pick(screens.first) ?? group.first {
                return Placement(screen: screen, isFallback: isFallback)
            }
        }

        let mirrorMaster = CGDisplayMirrorsDisplay(id)
        let mirroredScreen = (mirrorMaster != kCGNullDirectDisplay && mirrorMaster != id)
            ? NSScreen.screen(for: mirrorMaster) : nil
        let fallback = NSScreen.screen(for: id)
            ?? mirroredScreen
            ?? NSScreen.screen(for: state.arrangementTarget(for: id))
            ?? screens.first
        return fallback.map { Placement(screen: $0, isFallback: true) }
    }

    /// Re-places the panels when what placement depends on changes: the screens, the displays (asleep, active, kind;
    /// published after every refresh), blackouts, HiDPI helpers, pending mode changes and unconfirmed modes.
    private func observeChanges() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            self?.scheduleLayout()
        }
        let state = AppState.shared
        AppEvents.shared.displaysChanged.map { _ in () }
            .merge(with: state.$blackedOut.dropFirst().map { _ in () },
                   state.$hiDPIMirrors.dropFirst().map { _ in () },
                   state.$pendingModeChanges.dropFirst().map { _ in () },
                   state.$unconfirmedModeKeys.dropFirst().map { _ in () })
            .sink { [weak self] in self?.scheduleLayout() }
            .store(in: &cancellables)
    }

    private func stopObservingChanges() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        cancellables.removeAll()
    }

    /// One coalesced layout pass a moment later (@Published emits before the value changes), from the run loop in the
    /// common modes, so it also runs during menu tracking and modal sessions.
    private func scheduleLayout() {
        guard !layoutScheduled else { return }
        layoutScheduled = true
        MainRunLoop.perform(inModes: [.common]) { [weak self] in
            guard let self else { return }
            self.layoutScheduled = false
            if !self.controllers.isEmpty { self.layout() }
        }
    }
}

/// One "Keep this resolution?" HUD: title, the applied mode and display, a live countdown, "Revert" and "Keep".
///
/// A non-activating panel: it never activates Ekran and normally never takes the keyboard focus, so the frontmost app
/// keeps its keystrokes (a click on a button does not take it either). Only when no confirmed screen can show it (it
/// fell back to the changed display or to another pending display, all of which may show no picture) does it become
/// key: Esc then reverts, also blind. Keep needs a click or ⌘Return; there is no default button, so a stray or blind
/// Return or Enter never keeps a mode. Clicks and keys also work during modal sessions. Main thread only.
final class ModeConfirmationPanelController: NSObject {
    private static let width: CGFloat = 380
    private static let cornerRadius: CGFloat = 18

    private let panel: KeyablePanel
    private let modeLabel: NSTextField
    private let displayLabel: NSTextField
    private let countdownLabel: NSTextField
    private var shownSeconds = -1
    /// See the class comment: true while no confirmed screen can show the panel.
    private var takesFocus = false
    private let onKeep: () -> Void
    private let onRevert: () -> Void

    init(mode: String, display: String, deadline: Date, onKeep: @escaping () -> Void, onRevert: @escaping () -> Void) {
        self.onKeep = onKeep
        self.onRevert = onRevert
        modeLabel = HUDStyle.label(mode, font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium), color: .labelColor,
                                   alignment: .left)
        displayLabel = HUDStyle.label(display, font: .systemFont(ofSize: 12, weight: .regular), color: .secondaryLabelColor,
                                      alignment: .left)
        countdownLabel = HUDStyle.label("", font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                        color: .tertiaryLabelColor, alignment: .left)
        panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        configurePanel()
        updateCountdown(remaining: deadline.timeIntervalSinceNow)
    }

    func update(mode: String, display: String, deadline: Date) {
        modeLabel.stringValue = mode
        displayLabel.stringValue = display
        updateCountdown(remaining: deadline.timeIntervalSinceNow)
    }

    func updateCountdown(remaining: TimeInterval) {
        let seconds = max(1, Int(remaining.rounded(.up)))
        guard seconds != shownSeconds else { return }
        shownSeconds = seconds
        countdownLabel.stringValue = "Reverting in \(seconds) s"
    }

    var isVisible: Bool { panel.isVisible }
    var isKeyWindow: Bool { panel.isKeyWindow }

    func focus() {
        if panel.isVisible { panel.makeKey() }
    }

    /// Centers the panel slightly above the middle of `visibleFrame`; stacked panels go below each other.
    /// `takesFocus`: no confirmed screen can show the panel (see the class comment).
    /// Returns true when a visible panel newly transitioned to `takesFocus`; `ModeConfirmationPanels.layout` decides
    /// which single panel becomes key, so `place` itself never calls `makeKey()`.
    @discardableResult
    func place(in visibleFrame: NSRect, stackIndex: Int, takesFocus: Bool) -> Bool {
        let size = panel.frame.size
        let x = visibleFrame.midX - size.width / 2
        let top = visibleFrame.midY + visibleFrame.height * 0.12 + size.height / 2
        let y = top - size.height - CGFloat(stackIndex) * (size.height + 14)
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: max(visibleFrame.minY, y).rounded()))
        let gainedFocus = panel.isVisible && takesFocus && !self.takesFocus
        self.takesFocus = takesFocus
        if panel.isVisible && !takesFocus && panel.isKeyWindow {
            // A confirmed screen can show it again: let the frontmost app have its keystrokes back. A key window cannot
            // resign on request; ordering it out releases the focus, and orderFrontRegardless does not take it again.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        return gainedFocus
    }

    func present() {
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        } else {
            panel.orderFrontRegardless()
        }
        if takesFocus { panel.makeKey() }
    }

    func dismiss() {
        panel.orderOut(nil)
    }

    // MARK: Actions

    @objc private func keep(_ sender: Any?) {
        // The handler closes (and releases) this controller.
        withExtendedLifetime(self) { onKeep() }
    }

    @objc private func revert(_ sender: Any?) {
        withExtendedLifetime(self) { onRevert() }
    }

    // MARK: Building

    private func configurePanel() {
        panel.isReleasedWhenClosed = false
        // Above full-screen stream covers, software dimming overlays and OSDs (screen saver level), which would hide it
        // on a screen that otherwise shows a picture; below the blackout shield (blacked-out screens are never chosen).
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // Clicking a button must not take the keyboard focus from the frontmost app (makeKey() is explicit).
        panel.becomesKeyOnlyIfNeeded = true
        // Keep / Revert must work while any app-modal session runs (the countdown keeps running too).
        panel.worksWhenModal = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .none
        panel.title = "Keep this resolution?"
        panel.onCancel = { [weak self] in self?.revert(nil) }
        panel.onCommandReturn = { [weak self] in self?.keep(nil) }

        let content = makeContent()
        content.frame.size.width = Self.width
        content.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: ceil(max(content.fittingSize.height, 100)))
        panel.contentView = HUDStyle.background(size: size, cornerRadius: Self.cornerRadius, content: content)
        panel.setContentSize(size)
        panel.invalidateShadow()
    }

    private func makeContent() -> NSView {
        let icon = NSImageView()
        if let symbol = NSImage(systemSymbolName: "display", accessibilityDescription: nil) {
            icon.image = symbol.withSymbolConfiguration(.init(pointSize: 26, weight: .regular))
        }
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let title = HUDStyle.label("Keep this resolution?", font: HUDStyle.roundedFont(size: 17, weight: .semibold),
                                   color: .labelColor, alignment: .left)
        let texts = NSStackView(views: [title, modeLabel, displayLabel, countdownLabel])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 3
        texts.setCustomSpacing(5, after: title)
        texts.setCustomSpacing(6, after: displayLabel)

        let header = NSStackView(views: [icon, texts])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 12

        let revertButton = PanelButton(title: "Revert", target: self, action: #selector(revert(_:)))
        revertButton.keyEquivalent = "\u{1b}"
        // No key equivalent: KeyablePanel handles ⌘Return (see performKeyEquivalent there).
        let keepButton = PanelButton(title: "Keep", target: self, action: #selector(keep(_:)))
        // Never the keyboard focus: with Full Keyboard Access, Space would press a focused button, also blind.
        revertButton.refusesFirstResponder = true
        keepButton.refusesFirstResponder = true
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [spacer, revertButton, keepButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [header, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.appearance = NSAppearance(named: .vibrantDark)
        NSLayoutConstraint.activate([
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            header.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -40),
        ])
        return stack
    }
}

/// Borderless panels cannot become key by default; this one must when it takes the focus (Esc, ⌘Return).
private final class KeyablePanel: NSPanel {
    var onCancel: (() -> Void)?
    var onCommandReturn: (() -> Void)?

    /// kVK_Return and kVK_ANSI_KeypadEnter.
    private static let returnKeyCodes: Set<UInt16> = [0x24, 0x4C]

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// ⌘Return / ⌘Enter keeps. Not the Keep button's key equivalent: a "\r" key equivalent makes the button the
    /// window's default button, and AppKit presses the default button on a plain keypad Enter whatever its modifier
    /// mask (verified on macOS 27.2), so a blind Enter would keep the mode.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, Self.returnKeyCodes.contains(event.keyCode),
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, let onCommandReturn {
            if !event.isARepeat { onCommandReturn() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// A HUD button that the first click presses although the panel is not key and Ekran is not active.
private final class PanelButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
