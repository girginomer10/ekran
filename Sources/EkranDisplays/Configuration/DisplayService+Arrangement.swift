import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

extension DisplayService {
    // MARK: - Main display & arrangement

    /// The main display is the one at the global origin: every active, non-mirror display is translated by
    /// −origin(newMain) in a single transaction.
    public func setMainDisplay(_ id: DisplayID) throws {
        let label = displayLabel(id)
        let active = Self.activeDisplayIDs()
        guard active.contains(id) else { throw EkranError("\(label) is not active, so it can't become the main display.") }
        let master = CGDisplayMirrorsDisplay(id)
        if master != kCGNullDirectDisplay {
            throw EkranError("\(label) is mirroring \(displayLabel(master)). Stop mirroring first or make \(displayLabel(master)) the main display.")
        }
        let origin = CGDisplayBounds(id).origin
        if CGDisplayIsMain(id) == 1, origin == .zero {
            Log.debug(Self.category, "\(label) is already the main display")
            didChangeConfiguration(id, kind: .layout)
            return
        }
        let movable = active.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        do {
            try performConfiguration(.permanently) { config in
                for display in movable {
                    let bounds = CGDisplayBounds(display)
                    let x = Int32((bounds.minX - origin.x).rounded())
                    let y = Int32((bounds.minY - origin.y).rounded())
                    try check(CGConfigureDisplayOrigin(config, display, x, y), "move display \(display)")
                }
            }
        } catch {
            throw describeFailure(error, "Could not make \(label) the main display")
        }
        Log.info(Self.category, "\(label) is now the main display")
        didChangeConfiguration(id, kind: .layout)
        refreshAfterChange("main display")
    }

    public func setOrigins(_ origins: [DisplayID: CGPoint]) throws {
        guard !origins.isEmpty else { return }
        let active = Set(Self.activeDisplayIDs())
        var moves: [(DisplayID, Int32, Int32)] = []
        for (id, point) in origins.sorted(by: { $0.key < $1.key }) {
            guard active.contains(id) else { throw EkranError("\(displayLabel(id)) is not active and can't be moved.") }
            guard point.x.isFinite, point.y.isFinite, abs(point.x) < 1_000_000, abs(point.y) < 1_000_000 else {
                throw EkranError("Invalid position for \(displayLabel(id)).")
            }
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
                Log.warning(Self.category, "Not moving \(displayLabel(id)): it is a mirror")
                continue
            }
            let bounds = CGDisplayBounds(id)
            let x = Int32(point.x.rounded()), y = Int32(point.y.rounded())
            if Int32(bounds.minX) == x, Int32(bounds.minY) == y { continue }
            moves.append((id, x, y))
        }
        guard !moves.isEmpty else { return }
        do {
            try performConfiguration(.permanently) { config in
                for (id, x, y) in moves {
                    try check(CGConfigureDisplayOrigin(config, id, x, y), "move display \(id)")
                }
            }
        } catch {
            throw describeFailure(error, "Could not arrange the displays")
        }
        Log.info(Self.category, "Arranged displays: " + moves.map { "\($0.0) → (\($0.1), \($0.2))" }.joined(separator: ", "))
        moves.forEach { didChangeConfiguration($0.0, kind: .layout) }
        refreshAfterChange("arrangement")
    }

    // MARK: - Mirroring

    public func mirror(_ id: DisplayID, of master: DisplayID?) throws {
        let label = displayLabel(id)
        let online = Set(Self.onlineDisplayIDs())
        guard online.contains(id) else { throw EkranError("\(label) is not connected.") }

        guard let master else {
            try stopMirroring(for: id, label: label)
            return
        }
        guard master != id else { throw EkranError("A display can't mirror itself.") }
        guard online.contains(master) else { throw EkranError("\(displayLabel(master)) is not connected.") }
        // Mirror the root of an existing mirror set.
        var source = master
        let masterOfMaster = CGDisplayMirrorsDisplay(master)
        if masterOfMaster != kCGNullDirectDisplay { source = masterOfMaster }
        guard source != id else { throw EkranError("\(displayLabel(master)) already mirrors \(label).") }
        // A HiDPI-mirrored panel mirrors its helper screen. Mirroring it elsewhere replaces HiDPI, so turn HiDPI off
        // first: the helper hands the main display role back and is released instead of lingering as an invisible
        // desktop. The preference stays off (the user chose a different mirror). Also cancel a deferred HiDPI rebuild
        // (pending with no helper yet) without cancelling beginMirroring's own mirror(physical, of: helper).
        let (helper, pendingHiDPI): (DisplayID?, Bool) = MainThread.sync {
            let state = AppState.shared
            return (state.hiDPIMirrors[id], state.pendingHiDPISetups.contains(id))
        }
        let replacesHiDPI = (helper != nil && helper != source) || (helper == nil && pendingHiDPI)
        if replacesHiDPI, let virtualScreens = Services.virtualScreens {
            Log.info(Self.category, "\(label): turning HiDPI off to mirror \(displayLabel(source))")
            virtualScreens.disableHiDPIMirror(for: id)
            guard Self.isOnline(source) else { throw EkranError("\(displayLabel(source)) is not connected.") }
        }
        if CGDisplayMirrorsDisplay(id) == source {
            Log.debug(Self.category, "\(label) already mirrors \(displayLabel(source))")
            return
        }
        do {
            try performConfiguration(.permanently) { config in
                try check(CGConfigureDisplayMirrorOfDisplay(config, id, source), "mirror the display")
            }
        } catch {
            throw describeFailure(error, "Could not mirror \(displayLabel(source)) on \(label)")
        }
        Log.info(Self.category, "\(label) now mirrors \(displayLabel(source))")
        didChangeConfiguration(id, kind: .layout)
        refreshAfterChange("mirroring")
    }

    /// Stops mirroring for `id`: un-mirrors it, or (when it is a mirror master) un-mirrors its mirrors.
    private func stopMirroring(for id: DisplayID, label: String) throws {
        let targets: [DisplayID]
        if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
            targets = [id]
        } else {
            targets = Self.onlineDisplayIDs().filter { CGDisplayMirrorsDisplay($0) == id }
        }
        guard !targets.isEmpty else {
            Log.debug(Self.category, "\(label) is not part of a mirror set")
            return
        }
        do {
            try performConfiguration(.permanently) { config in
                for target in targets {
                    try check(CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay), "stop mirroring")
                }
            }
        } catch {
            throw describeFailure(error, "Could not stop mirroring \(label)")
        }
        Log.info(Self.category, "Stopped mirroring: \(targets.map(displayLabel).joined(separator: ", "))")
        targets.forEach { didChangeConfiguration($0, kind: .layout) }
        refreshAfterChange("mirroring stopped")
    }

    /// Un-mirrors every display that mirrors another one, except physical displays mirroring their HiDPI helper
    /// (those belong to VirtualScreenServicing and are turned off with disableHiDPIMirror).
    public func stopAllMirroring() throws {
        let hiDPIMirrors: [DisplayID: DisplayID] = MainThread.sync { AppState.shared.hiDPIMirrors }
        let targets = Self.onlineDisplayIDs().filter { id in
            let master = CGDisplayMirrorsDisplay(id)
            guard master != kCGNullDirectDisplay else { return false }
            return hiDPIMirrors[id] != master
        }
        guard !targets.isEmpty else {
            Log.debug(Self.category, "No mirroring to stop")
            return
        }
        do {
            try performConfiguration(.permanently) { config in
                for target in targets {
                    try check(CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay), "stop mirroring")
                }
            }
        } catch {
            throw describeFailure(error, "Could not stop mirroring")
        }
        Log.info(Self.category, "Stopped all mirroring (\(targets.count) display(s))")
        targets.forEach { didChangeConfiguration($0, kind: .layout) }
        refreshAfterChange("mirroring stopped")
    }

    // MARK: - Rotation

    public func setRotation(_ degrees: Int, for id: DisplayID) throws {
        let label = displayLabel(id)
        let normalized = ((degrees % 360) + 360) % 360
        guard [0, 90, 180, 270].contains(normalized) else {
            throw EkranError("Rotation must be 0°, 90°, 180° or 270° (got \(degrees)°).")
        }
        guard Self.isOnline(id) else { throw EkranError("\(label) is not connected.") }

        if DisplayInfoBuilder.normalizedRotation(CGDisplayRotation(id)) == normalized {
            didChangeConfiguration(id, kind: .property) { $0.protectedRotation = normalized }
            return
        }
        let monitorPanel = isKnownToMonitorPanel(id)
        let method: String? = MainThread.sync {
            if monitorPanel, EKMPCanChangeOrientation(id), EKMPSetOrientation(id, Int32(normalized)) { return "MonitorPanel" }
            if EKIOKitRotateDisplay(id, Int32(normalized)) { return "IOKit" }
            return nil
        }
        guard let method else { throw EkranError("\(label) can't be rotated.") }

        Log.info(Self.category, "\(label): rotation set to \(normalized)° via \(method)")
        didChangeConfiguration(id, kind: .property) { $0.protectedRotation = normalized }
        refreshAfterChange("rotation")
        verifyRotation(normalized, for: id, label: label)
    }

    /// Rotation is applied asynchronously by the system; report when it did not take effect.
    private func verifyRotation(_ degrees: Int, for id: DisplayID, label: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.isRunning, Self.isOnline(id) else { return }
            let actual = DisplayInfoBuilder.normalizedRotation(CGDisplayRotation(id))
            guard actual != degrees else { return }
            Log.warning(Self.category, "\(label): rotation is \(actual)° instead of \(degrees)°")
            AppState.shared.report(EkranError("\(label) did not accept the \(degrees)° rotation."), context: "Rotate display")
            self.scheduleRefresh(reason: "rotation check")
        }
    }
}
