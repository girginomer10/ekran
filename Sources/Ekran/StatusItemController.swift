import AppKit
import SwiftUI
import Combine
import EkranCore
import EkranMenuUI

/// Menu bar icon + popover hosting the SwiftUI MenuContentView.
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()
    private var outsideClickMonitor: Any?

    var isMenuShown: Bool { popover.isShown }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        let host = NSHostingController(rootView: MenuContentView()
            .environmentObject(AppState.shared)
            .environmentObject(SettingsStore.shared))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Ekran"
        }

        SettingsStore.shared.$settings
            .map(\.general.menuBarIcon)
            .removeDuplicates()
            .sink { [weak self] style in self?.updateIcon(style) }
            .store(in: &cancellables)
    }

    private func updateIcon(_ style: MenuBarIconStyle) {
        let image = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: "Ekran")
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: "Ekran")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
        } else if popover.isShown {
            closeMenu()
        } else {
            showMenu()
        }
    }

    func showMenu() {
        guard let button = statusItem.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closeMenu()
        }
    }

    func closeMenu() {
        if popover.isShown { popover.performClose(nil) }
        removeMonitor()
    }

    func popoverDidClose(_ notification: Notification) { removeMonitor() }

    private func removeMonitor() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        outsideClickMonitor = nil
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Ekran", action: #selector(openMenuAction), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Identify Displays", action: #selector(identifyAction), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Ekran", action: #selector(quitAction), keyEquivalent: "q").target = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openMenuAction() { showMenu() }
    @objc private func openSettingsAction() { Services.ui.openSettings(tab: nil, display: nil) }
    @objc private func identifyAction() { Services.display.identifyDisplays(duration: 3) }
    @objc private func quitAction() { NSApp.terminate(nil) }
}
