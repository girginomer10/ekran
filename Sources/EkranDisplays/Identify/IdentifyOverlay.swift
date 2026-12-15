import AppKit
import EkranCore

/// One label of the "Identify displays" overlay.
struct IdentifyEntry {
    var displayID: DisplayID
    /// NSScreen.frame (Cocoa global coordinates) the label is centered on.
    var screenFrame: CGRect
    var index: Int
    var title: String
    var subtitle: String
    var detail: String?
}

/// Borderless, non-activating, click-through HUD labels centered on displays.
/// `init` does no AppKit work; every other method must be called on the main thread.
final class IdentifyOverlayController {
    private var panels: [NSPanel] = []
    private var generation = 0
    /// A run-loop timer in the common modes: the labels (screen saver level, centered where alerts appear) also go
    /// away while a menu or a modal session runs.
    private var dismissTimer: Timer?

    private static let fadeInDuration: TimeInterval = 0.18
    private static let fadeOutDuration: TimeInterval = 0.35
    private static let cornerRadius: CGFloat = 22

    init() {}

    func show(entries: [IdentifyEntry], duration: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(.main))
        dismissAll(animated: false)
        guard !entries.isEmpty else { return }
        generation += 1
        let token = generation

        let shown = entries.map(Self.makePanel)
        panels = shown
        for panel in shown {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeInDuration
            for panel in shown { panel.animator().alphaValue = 1 }
        }

        dismissTimer = MainRunLoop.schedule(after: duration, inModes: [.common]) { [weak self] in
            guard let self, self.generation == token else { return }
            self.dismissAll(animated: true)
        }
    }

    func dismissAll(animated: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        dismissTimer?.invalidate()
        dismissTimer = nil
        let closing = panels
        panels.removeAll()
        guard !closing.isEmpty else { return }
        guard animated else {
            for panel in closing { panel.orderOut(nil) }
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fadeOutDuration
            for panel in closing { panel.animator().alphaValue = 0 }
        }, completionHandler: {
            for panel in closing { panel.orderOut(nil) }
        })
    }

    // MARK: - Panel

    private static func makePanel(for entry: IdentifyEntry) -> NSPanel {
        let content = makeContent(for: entry)
        let size = content.fittingSize
        let maxWidth = max(260, entry.screenFrame.width - 80)
        let width = min(max(size.width, 260), maxWidth)
        let height = size.height
        let frame = NSRect(x: entry.screenFrame.midX - width / 2, y: entry.screenFrame.midY - height / 2,
                           width: width, height: height).integral

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.title = "Identify \(entry.title)"
        panel.contentView = HUDStyle.background(size: frame.size, cornerRadius: cornerRadius, content: content)
        panel.setFrame(frame, display: false)
        panel.invalidateShadow()
        return panel
    }

    private static func makeContent(for entry: IdentifyEntry) -> NSView {
        let index = HUDStyle.label("\(entry.index)", font: HUDStyle.roundedFont(size: 96, weight: .bold), color: .labelColor)
        let title = HUDStyle.label(entry.title, font: HUDStyle.roundedFont(size: 24, weight: .semibold), color: .labelColor)
        let subtitle = HUDStyle.label(entry.subtitle, font: .monospacedDigitSystemFont(ofSize: 15, weight: .medium),
                                      color: .secondaryLabelColor)

        var views: [NSView] = [index, title, subtitle]
        if let detail = entry.detail, !detail.isEmpty {
            views.append(HUDStyle.label(detail, font: .systemFont(ofSize: 13, weight: .regular), color: .tertiaryLabelColor))
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.setCustomSpacing(2, after: index)
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 36, bottom: 26, right: 36)
        stack.appearance = NSAppearance(named: .vibrantDark)
        return stack
    }
}

extension DisplayService {
    public func identifyDisplays(duration: TimeInterval) {
        MainThread.run { [weak self] in
            guard let self else { return }
            let entries = self.identifyEntries()
            guard !entries.isEmpty else {
                Log.info(Self.category, "Identify displays: no visible display")
                return
            }
            let seconds = duration.isFinite ? duration.clamped(to: 0.5...60) : 3
            self.identifyOverlay.show(entries: entries, duration: seconds)
            Log.info(Self.category, "Identifying \(entries.count) display(s) for \(String(format: "%.1f", seconds)) s")
        }
    }

    /// One entry per visible screen, numbered in display order. Main thread only.
    private func identifyEntries() -> [IdentifyEntry] {
        let state = AppState.shared
        // HiDPI mirroring shows the helper virtual screen on the physical panel: label it with the physical display.
        let physicalForHelper = Dictionary(state.hiDPIMirrors.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        let infos = displays
        var screens = Self.screensByID()
        var entries: [IdentifyEntry] = []

        for info in infos {
            guard let screen = screens.removeValue(forKey: info.id) else { continue }
            let physical = physicalForHelper[info.id].flatMap { display(id: $0) }
            let subject = physical ?? info

            var subtitle: [String] = []
            if let mode = info.currentMode {
                subtitle.append(Format.size(mode.width, mode.height))
                if mode.refreshRate > 0 { subtitle.append(Format.hertz(mode.refreshRate)) }
                if mode.isHiDPI { subtitle.append("HiDPI") }
            } else {
                subtitle.append(Format.size(Int(screen.frame.width), Int(screen.frame.height)))
            }

            var detail: [String] = []
            if info.isMain { detail.append("Main display") }
            if physical != nil { detail.append("HiDPI mirroring") }
            let mirrors = infos.filter { $0.mirrorMaster == info.id && $0.id != physical?.id }.map { state.displayName($0) }
            if !mirrors.isEmpty { detail.append("Mirrored on " + mirrors.joined(separator: ", ")) }

            entries.append(IdentifyEntry(displayID: info.id, screenFrame: screen.frame, index: entries.count + 1,
                                         title: state.displayName(subject), subtitle: subtitle.joined(separator: " · "),
                                         detail: detail.isEmpty ? nil : detail.joined(separator: " · ")))
        }

        // Screens not enumerated yet (e.g. right after a reconfiguration): label them from NSScreen.
        for screen in NSScreen.screens {
            guard let id = screen.displayID, screens.removeValue(forKey: id) != nil else { continue }
            let size = Format.size(Int(screen.frame.width), Int(screen.frame.height))
            entries.append(IdentifyEntry(displayID: id, screenFrame: screen.frame, index: entries.count + 1,
                                         title: screen.localizedName, subtitle: size, detail: nil))
        }
        return entries
    }
}
