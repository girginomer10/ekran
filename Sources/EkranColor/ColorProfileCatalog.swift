import Foundation
import ColorSync
import CoreGraphics
import EkranCore

// MARK: - ICC header

/// The fields of a 128-byte ICC profile header the catalog needs.
struct ICCHeader {
    /// Profile/device class, e.g. "mntr" (display), "spac" (color space), "prtr" (printer).
    var deviceClass: String
    /// Data color space, e.g. "RGB ", "GRAY", "CMYK".
    var colorSpace: String

    static func read(from url: URL) -> ICCHeader? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 128), data.count >= 40 else { return nil }
        let bytes = [UInt8](data)
        func fourCC(_ offset: Int) -> String { String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self) }
        // Bytes 36...39 carry the 'acsp' file signature of every valid ICC profile.
        guard fourCC(36) == "acsp" else { return nil }
        return ICCHeader(deviceClass: fourCC(12), colorSpace: fourCC(16))
    }

    /// Usable as a display profile: display-class (or color-space-class working space) describing RGB.
    /// Gray, CMYK, Lab, abstract and named-color profiles cannot describe a display.
    var isDisplayUsable: Bool {
        colorSpace == "RGB " && (deviceClass == "mntr" || deviceClass == "spac")
    }

    var colorSpaceLabel: String? {
        let trimmed = colorSpace.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Catalog

/// Installed ICC profiles usable for displays. Scans are cheap (~10 ms) but cached: a stale cache
/// (older than 30 s) is returned immediately while a background refresh runs.
final class ColorProfileCatalog {
    private let lock = NSLock()
    private var cache: [ColorProfileInfo]?
    private var cachedAt: Date = .distantPast
    private var refreshing = false
    private let queue = DispatchQueue(label: "app.ekran.color.profiles", qos: .utility)
    private static let maxAge: TimeInterval = 30

    static var directories: [URL] {
        [
            URL(fileURLWithPath: "/System/Library/ColorSync/Profiles", isDirectory: true),
            URL(fileURLWithPath: "/Library/ColorSync/Profiles", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/ColorSync/Profiles", isDirectory: true),
        ]
    }

    func profiles() -> [ColorProfileInfo] {
        lock.lock()
        if let cache {
            if Date().timeIntervalSince(cachedAt) > Self.maxAge, !refreshing {
                refreshing = true
                queue.async { [weak self] in self?.refreshNow() }
            }
            lock.unlock()
            return cache
        }
        lock.unlock()
        return refreshNow()
    }

    /// Fills the cache in the background so the first UI request is instant.
    func prewarm() {
        lock.lock()
        let needed = cache == nil && !refreshing
        if needed { refreshing = true }
        lock.unlock()
        if needed { queue.async { [weak self] in self?.refreshNow() } }
    }

    /// Marks the cache stale (profiles installed/removed); the next request triggers a refresh.
    func invalidate() {
        lock.lock()
        cachedAt = .distantPast
        lock.unlock()
    }

    @discardableResult
    private func refreshNow() -> [ColorProfileInfo] {
        let list = Self.scan()
        lock.lock()
        cache = list
        cachedAt = Date()
        refreshing = false
        lock.unlock()
        Log.debug(colorLog, "Found \(list.count) display color profiles")
        return list
    }

    /// Recursively scans the ColorSync profile folders for display-usable .icc/.icm files, sorted by name.
    static func scan() -> [ColorProfileInfo] {
        let fileManager = FileManager.default
        var result: [ColorProfileInfo] = []
        var seen = Set<String>()
        for directory in directories {
            guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in enumerator {
                let ext = url.pathExtension.lowercased()
                guard ext == "icc" || ext == "icm" else { continue }
                guard seen.insert(url.standardizedFileURL.resolvingSymlinksInPath().path).inserted else { continue }
                if let info = makeInfo(url: url, requireDisplayUsable: true) { result.append(info) }
            }
        }
        result.sort { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.path < b.path : order == .orderedAscending
        }
        return result
    }

    /// Builds the catalog entry for a profile file (nil if it is not a readable ICC profile).
    static func makeInfo(url: URL, requireDisplayUsable: Bool) -> ColorProfileInfo? {
        guard let header = ICCHeader.read(from: url) else { return nil }
        if requireDisplayUsable && !header.isDisplayUsable { return nil }
        let path = url.standardizedFileURL.path
        let name = description(of: url) ?? url.deletingPathExtension().lastPathComponent
        return ColorProfileInfo(name: name, path: path, colorSpace: header.colorSpaceLabel, isSystem: path.hasPrefix("/System/"))
    }

    /// The profile's localized description ('desc' tag) via ColorSync.
    static func description(of url: URL) -> String? {
        guard let profile = ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue(),
              let description = ColorSyncProfileCopyDescriptionString(profile)?.takeRetainedValue() else { return nil }
        let trimmed = (description as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The profile ColorSync currently uses for the display, resolved to a catalog entry when possible.
    func currentProfile(for id: DisplayID) -> ColorProfileInfo? {
        guard let url = ColorSyncDisplay.currentProfileURL(for: id) else { return nil }
        let path = url.standardizedFileURL.path
        if let known = profiles().first(where: { $0.path == path }) { return known }
        if let info = Self.makeInfo(url: url, requireDisplayUsable: false) { return info }
        return ColorProfileInfo(name: url.deletingPathExtension().lastPathComponent, path: path, colorSpace: nil,
                                isSystem: path.hasPrefix("/System/"))
    }
}

// MARK: - ColorSync device access

/// Display device profiles through the public ColorSync device API.
/// (Swift imports these ColorSync constants and functions as Unmanaged — hence takeUnretainedValue/takeRetainedValue.)
enum ColorSyncDisplay {
    static func uuid(for id: DisplayID) -> CFUUID? {
        CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
    }

    static func deviceInfo(for id: DisplayID) -> [String: Any]? {
        guard let uuid = uuid(for: id),
              let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?.takeRetainedValue()
        else { return nil }
        return (info as NSDictionary) as? [String: Any]
    }

    /// Custom profile first (kColorSyncCustomProfiles), else the factory profile of the default profile ID.
    static func currentProfileURL(for id: DisplayID) -> URL? {
        guard let info = deviceInfo(for: id) else { return nil }
        let customKey = kColorSyncCustomProfiles.takeUnretainedValue() as String
        let factoryKey = kColorSyncFactoryProfiles.takeUnretainedValue() as String
        let defaultIDKey = kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String
        let urlKey = kColorSyncDeviceProfileURL.takeUnretainedValue() as String

        let factory = info[factoryKey] as? [String: Any]
        let defaultProfileID = factory?[defaultIDKey] as? String

        if let custom = info[customKey] as? [String: Any] {
            for key in [defaultProfileID, defaultIDKey].compactMap({ $0 }) {
                if let url = fileURL(custom[key]) { return url }
            }
            let urls = custom.values.compactMap(fileURL)
            if urls.count == 1 { return urls[0] }
        }
        if let factory {
            if let profileID = defaultProfileID, let entry = factory[profileID] as? [String: Any], let url = fileURL(entry[urlKey]) {
                return url
            }
            // Devices with a single factory profile may omit the default profile ID.
            let entries = factory.filter { $0.key != defaultIDKey }.compactMap { ($0.value as? [String: Any]).flatMap { fileURL($0[urlKey]) } }
            if let first = entries.first { return first }
        }
        return nil
    }

    /// Sets (url) or clears (nil → factory profile) the custom default profile of the display.
    static func setCustomProfile(_ url: URL?, name: String?, for id: DisplayID) throws {
        guard let uuid = uuid(for: id) else {
            throw EkranError("This display is not registered with ColorSync.")
        }
        var value: AnyObject = kCFNull
        if let url {
            let label = name ?? url.deletingPathExtension().lastPathComponent
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw EkranError("The color profile “\(label)” could not be found.")
            }
            guard let header = ICCHeader.read(from: url), ColorSyncProfileCreateWithURL(url as CFURL, nil)?.takeRetainedValue() != nil else {
                throw EkranError("“\(label)” is not a valid ICC color profile.")
            }
            guard header.isDisplayUsable else {
                throw EkranError("“\(label)” is not an RGB display profile.")
            }
            value = url as NSURL
        }
        let profileInfo: NSDictionary = [kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String: value]
        guard ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid, profileInfo as CFDictionary) else {
            throw EkranError("macOS refused to change the color profile.")
        }
    }

    private static func fileURL(_ value: Any?) -> URL? {
        if let url = value as? URL { return url }
        if let string = value as? String, !string.isEmpty {
            return string.hasPrefix("file:") ? URL(string: string) : URL(fileURLWithPath: string)
        }
        return nil
    }
}
