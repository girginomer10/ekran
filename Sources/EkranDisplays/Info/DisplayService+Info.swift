import AppKit
import CoreGraphics
import EkranCore
import EkranPrivate

extension DisplayService {
    // MARK: - EDID

    public func edid(for id: DisplayID) -> Data? {
        guard let key = key(for: id) else { return nil }
        let cached = edidStore.read { store in (store.data[key], store.misses.contains(key)) }
        if let data = cached.0 { return data }
        if cached.1 { return nil }
        let coreDisplay = extrasStore.read { $0[id]?.coreDisplay } ?? Self.coreDisplayInfo(id)
        let data = EDIDSource.read(displayID: id, coreDisplay: coreDisplay)
        edidStore.write { store in
            if let data { store.data[key] = data } else { store.misses.insert(key) }
        }
        return data
    }

    public func parsedEDID(for id: DisplayID) -> EDIDInfo? {
        edidDetails(for: id)?.info
    }

    func edidDetails(for id: DisplayID) -> EDIDDetails? {
        edid(for: id).flatMap(EDIDParser.parse)
    }

    /// Reads missing EDIDs in the background after a refresh so the info pane never waits for IOKit.
    func prefetchEDIDs(infos: [DisplayInfo], extras: [DisplayID: DisplayExtras]) {
        let jobs = infos
            .filter { $0.kind == .external || $0.kind == .builtIn }
            .filter { info in edidStore.read { $0.data[info.key] == nil } }
            .map { (id: $0.id, key: $0.key, coreDisplay: extras[$0.id]?.coreDisplay) }
        guard !jobs.isEmpty else { return }
        backgroundQueue.async { [weak self] in
            for job in jobs {
                guard let self else { return }
                if self.edidStore.read({ $0.data[job.key] != nil }) { continue }
                let data = EDIDSource.read(displayID: job.id, coreDisplay: job.coreDisplay)
                self.edidStore.write { store in
                    if let data { store.data[job.key] = data } else { store.misses.insert(job.key) }
                }
                Log.debug(Self.category, data.map { "EDID for display \(job.id): \($0.count) bytes" } ?? "No EDID for display \(job.id)")
            }
        }
    }

    // MARK: - Information rows

    public func infoRows(for id: DisplayID) -> [InfoRow] {
        var info = display(id: id)
        var extras = extrasStore.read { $0[id] }
        if info == nil, Thread.isMainThread, Self.isOnline(id),
           let snapshot = collectSnapshot(for: id, screen: NSScreen.screen(for: id), online: Set(Self.onlineDisplayIDs())) {
            info = snapshot.info
            extras = snapshot.extras
        }
        guard let info else {
            let disconnected = disconnectedStore.read { $0.first { $0.id == id } }
            var rows = [InfoRow("Display ID", "\(id)"), InfoRow("Status", disconnected != nil ? "Disconnected by Ekran" : "Not connected")]
            if let disconnected {
                rows.insert(InfoRow("Name", disconnected.name), at: 0)
                rows.append(InfoRow("Key", disconnected.key.rawValue))
            }
            return rows
        }

        let set = modeSet(for: id)
        let edid = edidDetails(for: id)
        let coreDisplay = extras?.coreDisplay ?? [:]
        let monitorPanel = extras?.monitorPanel ?? [:]
        var rows = RowBuilder()

        // Identity
        rows.add("Name", info.name)
        if Thread.isMainThread, let alias = SettingsStore.shared.settings.displays[info.key]?.alias, !alias.isEmpty {
            rows.add("Alias", alias)
        }
        rows.add("Kind", info.kind.label)
        rows.add("Vendor", vendorDescription(info.vendorID))
        rows.add("Product ID", info.productID > 0 ? String(format: "0x%04X (%u)", info.productID, info.productID) : nil)
        rows.add("Serial number", serialDescription(info: info, edid: edid, framebuffer: extras?.framebuffer))
        rows.add("Manufactured", manufactureDescription(year: info.manufactureYear ?? edid?.info.year,
                                                        week: info.manufactureWeek ?? edid?.info.week))
        rows.add("Display ID", "\(info.id)")
        rows.add("Key", info.key.rawValue)

        // Current mode
        if let mode = info.currentMode ?? currentMode(for: id) {
            rows.add("Resolution", "\(Format.size(mode.width, mode.height)) pt")
            rows.add("Pixels", Format.size(mode.pixelWidth, mode.pixelHeight))
            rows.add("Scale", mode.isHiDPI ? String(format: "%gx (HiDPI)", (mode.scale * 100).rounded() / 100) : "1x")
            var refresh = mode.refreshRate > 0 ? Format.hertz(mode.refreshRate) : "Unknown"
            if mode.isVRR {
                if let minimum = set.minRefreshByID[mode.modeID], minimum > 0, minimum < mode.refreshRate {
                    refresh += " · Variable (\(Format.hertz(minimum)) – \(Format.hertz(mode.refreshRate)))"
                } else {
                    refresh += " · Variable"
                }
            }
            if mode.isProMotion { refresh += " · ProMotion" }
            rows.add("Refresh rate", refresh)
            rows.add("Mode", "#\(mode.modeID)\(mode.isHidden ? " (hidden)" : "")\(mode.isNative ? " · native" : "")\(mode.isDefault ? " · default" : "")")
        }
        if let bits = extras?.bitsPerSample, bits > 0 { rows.add("Bit depth", "\(bits) bits per channel") }
        let native = nativePixels(set: set, coreDisplay: coreDisplay)
        if let native { rows.add("Native resolution", Format.size(native.width, native.height)) }

        // Physical
        if info.physicalSizeMM.width > 0, info.physicalSizeMM.height > 0 {
            rows.add("Physical size", String(format: "%.0f × %.0f mm", info.physicalSizeMM.width, info.physicalSizeMM.height))
            if let diagonal = info.diagonalInches, diagonal > 0 {
                rows.add("Diagonal", String(format: "%.1f in", diagonal))
                // Diagonal pixels over diagonal inches does not depend on rotation.
                let pixels = native ?? info.currentMode.map { (width: $0.pixelWidth, height: $0.pixelHeight) }
                if let pixels, pixels.width > 0, pixels.height > 0 {
                    let diagonalPixels = (Double(pixels.width * pixels.width + pixels.height * pixels.height)).squareRoot()
                    rows.add("Pixel density", String(format: "%.0f ppi", diagonalPixels / diagonal))
                }
            }
        }

        // Connection & configuration
        rows.add("Transport", transportDescription(info: info, framebuffer: extras?.framebuffer))
        rows.add("Main display", Format.yesNo(info.isMain))
        rows.add("Mirroring", mirroringDescription(info))
        rows.add("Rotation", "\(info.rotation)°\(info.canRotate ? "" : " (fixed)")")
        rows.add("State", info.isAsleep ? "Asleep" : (info.isActive ? "Active" : "Inactive"))
        rows.add("HDR supported", Format.yesNo(info.supportsHDR))
        if info.supportsHDR { rows.add("HDR enabled", Format.yesNo(info.isHDREnabled)) }
        rows.add("EDR headroom", info.edrHeadroom > 1.001 ? String(format: "%.2f×", info.edrHeadroom) : "None (SDR)")
        if info.isBuiltIn || info.hasNotch {
            let belowNotch = info.hasNotch && (info.currentMode?.isBelowNotch ?? false)
            rows.add("Notch", info.hasNotch ? (belowNotch ? "Yes (the current mode stays below it)" : "Yes") : "No")
        }
        if info.supportsUnderscan {
            // MonitorPanel's underscan is the image scale in 1/100 % (maxUnderscan = full size = off).
            let current = Value.int(monitorPanel["underscan"])
            let maximum = Value.int(monitorPanel["maxUnderscan"])
            if let current, let maximum, maximum > 0 {
                rows.add("Underscan", current >= maximum ? "Supported (off)"
                                                         : String(format: "Supported (image at %.0f%%)", Double(current) / Double(maximum) * 100))
            } else {
                rows.add("Underscan", "Supported")
            }
        } else {
            rows.add("Underscan", "Not supported")
        }
        if info.hasXDRPresets { rows.add("Reference presets", "Available") }
        rows.add("IO location", extras?.ioLocation)
        rows.add("Virtual", info.kind == .virtual ? (info.isOwnVirtual ? "Yes (created by Ekran)" : "Yes") : "No")

        // EDID
        if let edid {
            let edidInfo = edid.info
            var summary = "\(edidInfo.version) · \(edidInfo.raw.count) bytes"
            if edidInfo.extensionCount > 0 {
                summary += " · \(edidInfo.extensionCount) extension\(edidInfo.extensionCount == 1 ? "" : "s")"
                if let list = edid.extensionSummary { summary += " (\(list))" }
            }
            rows.add("EDID", summary)
            rows.add("EDID manufacturer", edidInfo.manufacturerID)
            rows.add("EDID product name", edidInfo.monitorName)
            rows.add("EDID product code", String(format: "0x%04X", edidInfo.productCode))
            if edidInfo.maxHorizontalSizeCM > 0, edidInfo.maxVerticalSizeCM > 0 {
                rows.add("EDID image size", "\(edidInfo.maxHorizontalSizeCM) × \(edidInfo.maxVerticalSizeCM) cm")
            }
            rows.add("Signal", edidInfo.isDigital ? "Digital" : "Analog")
            rows.add("Gamma", edidInfo.gamma.map { String(format: "%.2f", $0) })
            rows.add("Preferred timing", edidInfo.preferredTiming)
            if let limits = edid.rangeLimits {
                var text = "\(limits.minVerticalHz)–\(limits.maxVerticalHz) Hz · \(limits.minHorizontalKHz)–\(limits.maxHorizontalKHz) kHz"
                if let clock = limits.maxPixelClockMHz { text += " · ≤ \(clock) MHz" }
                rows.add("Supported range", text)
            }
            if let hdr = edid.hdr {
                var parts: [String] = []
                if !hdr.transferFunctions.isEmpty { parts.append(hdr.transferFunctions.joined(separator: ", ")) }
                if let peak = hdr.maxLuminance { parts.append(String(format: "peak %.0f nits", peak)) }
                if let average = hdr.maxFrameAverageLuminance { parts.append(String(format: "frame average %.0f nits", average)) }
                if let minimum = hdr.minLuminance, minimum > 0 { parts.append(String(format: "minimum %.4f nits", minimum)) }
                rows.add("HDR metadata", parts.joined(separator: " · "))
            }
            if !edid.colorFormats.isEmpty { rows.add("Color formats", edid.colorFormats.joined(separator: ", ")) }
            if !edid.features.isEmpty { rows.add("EDID features", edid.features.joined(separator: ", ")) }
        } else if info.kind == .external {
            rows.add("EDID", "Not available")
        }
        return rows.rows
    }

    // MARK: Row helpers

    private struct RowBuilder {
        private(set) var rows: [InfoRow] = []
        private var labels = Set<String>()

        mutating func add(_ label: String, _ value: String?) {
            guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty, labels.insert(label).inserted else { return }
            rows.append(InfoRow(label, value))
        }
    }

    private func vendorDescription(_ vendor: UInt32) -> String? {
        guard vendor > 0 else { return nil }
        let hex = String(format: "0x%04X", vendor)
        if vendor == EkranApp.virtualVendorID { return "\(hex) (Ekran)" }
        return Format.pnpID(vendor).map { "\(hex) (\($0))" } ?? hex
    }

    private func serialDescription(info: DisplayInfo, edid: EDIDDetails?, framebuffer: FramebufferInfo?) -> String? {
        let numeric: String? = info.serialNumber != 0 && info.serialNumber != 0xFFFF_FFFF ? "\(info.serialNumber)" : nil
        let text = edid?.info.monitorSerial ?? Value.string(framebuffer?.productAttributes["AlphanumericSerialNumber"])
        switch (text, numeric) {
        case let (text?, numeric?) where text != numeric: return "\(text) (\(numeric))"
        case let (text?, _): return text
        case let (nil, numeric?): return numeric
        default: return nil
        }
    }

    private func manufactureDescription(year: Int?, week: Int?) -> String? {
        guard let year, (1990...2200).contains(year) else { return nil }
        guard let week else { return "\(year)" }
        switch week {
        case 1...54: return "Week \(week), \(year)"
        case 0xFF: return "Model year \(year)"
        default: return "\(year)"
        }
    }

    private func nativePixels(set: ModeSet, coreDisplay: [String: Any]) -> (width: Int, height: Int)? {
        if let native = set.nativeMode { return (native.pixelWidth, native.pixelHeight) }
        if let width = Value.int(coreDisplay["kCGDisplayPixelWidth"]), let height = Value.int(coreDisplay["kCGDisplayPixelHeight"]),
           width > 0, height > 0 {
            return (width, height)
        }
        return nil
    }

    private func transportDescription(info: DisplayInfo, framebuffer: FramebufferInfo?) -> String? {
        guard var text = info.transport else { return nil }
        if info.kind == .external, let upstream = framebuffer?.transportUpstream, let downstream = framebuffer?.transportDownstream,
           upstream.caseInsensitiveCompare(downstream) != .orderedSame {
            text += " (\(upstream) → \(downstream))"
        }
        return text
    }

    private func mirroringDescription(_ info: DisplayInfo) -> String {
        if let master = info.mirrorMaster { return "Mirrors \(displayLabel(master))" }
        let mirrors = displays.filter { $0.mirrorMaster == info.id }
        if !mirrors.isEmpty { return "Mirrored on " + mirrors.map { displayLabel($0.id) }.joined(separator: ", ") }
        return info.isInMirrorSet ? "In a mirror set" : "Off"
    }
}
