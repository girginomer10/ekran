import Foundation
import EkranCore

/// System display override files:
/// /Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<hex>/DisplayProductID-<hex>
/// with DisplayProductName, DisplayVendorID, DisplayProductID and scale-resolutions (HiDPI "looks like" sizes).
///
/// Installing and removing needs an administrator password; the prompt never blocks the main thread and the
/// completions run on the main thread (nil = success).
enum DisplayOverrides {
    static let root = "/Library/Displays/Contents/Resources/Overrides"

    static func directory(vendor: UInt32) -> String {
        "\(root)/DisplayVendorID-\(String(vendor, radix: 16))"
    }

    static func path(vendor: UInt32, product: UInt32) -> String {
        "\(directory(vendor: vendor))/DisplayProductID-\(String(product, radix: 16))"
    }

    // MARK: Encoding

    /// 16 bytes, big-endian: [width*2, height*2, 0x00000001, 0x00200000] = HiDPI mode that looks like width×height.
    static func encode(_ size: ResolutionSize) -> Data {
        var data = Data(capacity: 16)
        for value in [UInt32(size.width * 2), UInt32(size.height * 2), 0x0000_0001, 0x0020_0000] {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Decodes a scale-resolutions entry (8, 12 or 16 bytes; the first two words are the backing pixels).
    static func decode(_ data: Data) -> ResolutionSize? {
        guard data.count >= 8 else { return nil }
        let bytes = [UInt8](data)
        func word(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        }
        let pixelWidth = Int(word(0)), pixelHeight = Int(word(4))
        guard pixelWidth >= 2, pixelHeight >= 2 else { return nil }
        return ResolutionSize(width: pixelWidth / 2, height: pixelHeight / 2)
    }

    // MARK: Status

    /// The display if override files can apply to it, otherwise the reason why not.
    private static func eligibility(for id: DisplayID) -> Result<DisplayInfo, EkranError> {
        guard let info = Services.display?.display(id: id) ?? AppState.shared.display(id) else {
            return .failure(EkranError("The display is not connected."))
        }
        switch info.kind {
        case .builtIn:
            return .failure(EkranError("Built-in displays already provide HiDPI modes and can't use override files."))
        case .virtual:
            return .failure(EkranError("Virtual screens are configured directly in Ekran."))
        case .sidecar, .airPlay:
            return .failure(EkranError("Override files only apply to physically connected displays."))
        case .external, .unknown:
            break
        }
        guard info.vendorID != 0 || info.productID != 0 else {
            return .failure(EkranError("\(Displays.name(info)) doesn't report vendor and product IDs."))
        }
        return .success(info)
    }

    static func status(for id: DisplayID) -> OverrideStatus {
        switch eligibility(for: id) {
        case .failure(let error):
            return .unsupported(reason: error.message)
        case .success(let info):
            let file = path(vendor: info.vendorID, product: info.productID)
            guard FileManager.default.fileExists(atPath: file) else { return .notInstalled }
            return .installed(path: file, resolutions: readResolutions(atPath: file))
        }
    }

    private static func readPlist(atPath file: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist
    }

    private static func readResolutions(atPath file: String) -> [ResolutionSize] {
        guard let plist = readPlist(atPath: file), let entries = plist["scale-resolutions"] as? [Any] else { return [] }
        var seen = Set<ResolutionSize>()
        return entries.compactMap { ($0 as? Data).flatMap(decode) }.filter { seen.insert($0).inserted }
    }

    // MARK: Install / remove (main thread)

    /// Builds the override plist (keeping keys other tools added to an existing override).
    private static func overrideData(for info: DisplayInfo, options: OverrideOptions,
                                     resolutions: [ResolutionSize], file: String) throws -> Data {
        var plist = readPlist(atPath: file) ?? [:]
        plist["DisplayVendorID"] = Int(info.vendorID)
        plist["DisplayProductID"] = Int(info.productID)
        if let rawName = options.displayName {
            let newName = rawName.trimmed
            if newName.isEmpty {
                plist.removeValue(forKey: "DisplayProductName")
            } else {
                plist["DisplayProductName"] = newName
            }
        }
        if resolutions.isEmpty {
            plist.removeValue(forKey: "scale-resolutions")
        } else {
            plist["scale-resolutions"] = resolutions.map(encode)
        }
        guard plist["scale-resolutions"] != nil || plist["DisplayProductName"] != nil else {
            throw EkranError("Add at least one HiDPI resolution or a display name.")
        }
        do {
            return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        } catch {
            throw EkranError("The override file could not be created: \(error.localizedDescription)")
        }
    }

    static func install(for id: DisplayID, options: OverrideOptions, completion: @escaping (Error?) -> Void) {
        let info: DisplayInfo
        let resolutions: [ResolutionSize]
        let file: String
        let folder: String
        let data: Data
        do {
            info = try eligibility(for: id).get()
            var seen = Set<ResolutionSize>()
            resolutions = options.hiDPIResolutions
                .filter { seen.insert($0).inserted }
                .sorted { $0.width * $0.height > $1.width * $1.height }
            for size in resolutions where !(320...8192).contains(size.width) || !(200...8192).contains(size.height) {
                throw EkranError("\(size.width)×\(size.height) is not a valid HiDPI resolution.")
            }
            file = path(vendor: info.vendorID, product: info.productID)
            folder = directory(vendor: info.vendorID)
            data = try overrideData(for: info, options: options, resolutions: resolutions, file: file)
        } catch {
            DispatchQueue.main.async { completion(error) }
            return
        }
        let name = Displays.name(info)

        // Nothing is staged in a user-writable place: the plist travels base64-encoded inside the privileged command,
        // root decodes it into a directory it just created (mode 0700), checks it and installs it with fixed
        // ownership and mode. Base64 only contains [A-Za-z0-9+/=], so it is safe inside single quotes.
        let q = PrivilegedShell.shellQuote
        let script = [
            "umask 022",
            "d=$(/usr/bin/mktemp -d /private/tmp/ekran-override.XXXXXX) || exit 1",
            "printf '%s' '\(data.base64EncodedString())' | /usr/bin/base64 -D > \"$d/override.plist\""
                + " && /usr/bin/plutil -lint -s \"$d/override.plist\""
                + " && /bin/mkdir -p \(q(folder))"
                + " && /usr/bin/install -m 644 -o root -g wheel \"$d/override.plist\" \(q(file))",
            "status=$?",
            "/bin/rm -rf \"$d\"",
            "exit $status",
        ].joined(separator: "; ")
        PrivilegedShell.run(script, prompt: "Ekran wants to install a display override for “\(name)”.") { result in
            if case .failure(let error) = result {
                completion(error)
                return
            }
            // Verify what was installed: exactly our bytes, a plist for this display.
            guard let installed = FileManager.default.contents(atPath: file), installed == data,
                  let plist = readPlist(atPath: file),
                  (plist["DisplayVendorID"] as? Int) == Int(info.vendorID),
                  (plist["DisplayProductID"] as? Int) == Int(info.productID)
            else {
                Log.error(automationLog, "The display override at \(file) is missing or differs from what was requested")
                completion(EkranError("The display override could not be installed."))
                return
            }
            Log.info(automationLog, "Installed display override for \(name) at \(file) (\(resolutions.count) HiDPI resolution(s))")
            #if arch(arm64)
            if !resolutions.isEmpty {
                Log.info(automationLog, "On Apple silicon macOS may ignore added scaled resolutions; HiDPI mirroring is the fallback")
            }
            #endif
            completion(nil)
        }
    }

    static func remove(for id: DisplayID, completion: @escaping (Error?) -> Void) {
        let info: DisplayInfo
        switch eligibility(for: id) {
        case .success(let value):
            info = value
        case .failure(let error):
            DispatchQueue.main.async { completion(error) }
            return
        }
        let name = Displays.name(info)
        let file = path(vendor: info.vendorID, product: info.productID)
        guard FileManager.default.fileExists(atPath: file) else {
            DispatchQueue.main.async { completion(EkranError("No display override is installed for \(name).")) }
            return
        }
        let q = PrivilegedShell.shellQuote
        let folder = directory(vendor: info.vendorID)
        let script = "/bin/rm -f \(q(file)) && { /bin/rmdir \(q(folder)) 2>/dev/null || true; }"
        PrivilegedShell.run(script, prompt: "Ekran wants to remove the display override for “\(name)”.") { result in
            if case .failure(let error) = result {
                completion(error)
                return
            }
            guard !FileManager.default.fileExists(atPath: file) else {
                completion(EkranError("The display override could not be removed."))
                return
            }
            Log.info(automationLog, "Removed display override for \(name)")
            completion(nil)
        }
    }
}

/// /usr/local/bin/ekran → the app's executable (the binary doubles as the CLI client).
enum CommandLineTool {
    static let linkPath = "/usr/local/bin/ekran"

    static var executablePath: String? {
        Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }

    static var isInstalled: Bool {
        guard let executable = executablePath,
              let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
        else { return false }
        let base = URL(fileURLWithPath: (linkPath as NSString).deletingLastPathComponent, isDirectory: true)
        let resolved = URL(fileURLWithPath: destination, relativeTo: base).standardizedFileURL.resolvingSymlinksInPath().path
        return resolved == executable
    }

    /// Main thread; `completion` runs on the main thread (nil = success).
    static func install(completion: @escaping (Error?) -> Void) {
        func finish(_ error: Error?) { DispatchQueue.main.async { completion(error) } }
        guard let executable = executablePath else {
            finish(EkranError("Ekran's executable could not be located."))
            return
        }
        if isInstalled {
            finish(nil)
            return
        }
        let fm = FileManager.default
        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: linkPath)) != nil
        if !isSymlink && fm.fileExists(atPath: linkPath) {
            finish(EkranError("\(linkPath) already exists and is not a link to Ekran. Remove it first, then try again."))
            return
        }
        if Bundle.main.bundleURL.pathExtension != "app" {
            Log.warning(automationLog, "Installing the command line tool for a binary outside an app bundle: \(executable)")
        }
        let folder = (linkPath as NSString).deletingLastPathComponent
        // No password needed when /usr/local/bin is writable (e.g. Homebrew setups).
        if fm.isWritableFile(atPath: folder) {
            do {
                if isSymlink { try fm.removeItem(atPath: linkPath) }
                try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: executable)
            } catch {
                Log.info(automationLog, "Direct symlink failed (\(error.localizedDescription)); asking for administrator privileges")
            }
        }
        if isInstalled {
            Log.info(automationLog, "Installed command line tool at \(linkPath) → \(executable)")
            finish(nil)
            return
        }
        let q = PrivilegedShell.shellQuote
        PrivilegedShell.run("/bin/mkdir -p \(q(folder)) && /bin/ln -sfn \(q(executable)) \(q(linkPath))",
                            prompt: "Ekran wants to install the “ekran” command line tool.") { result in
            if case .failure(let error) = result {
                completion(error)
                return
            }
            guard isInstalled else {
                completion(EkranError("The command line tool could not be installed."))
                return
            }
            Log.info(automationLog, "Installed command line tool at \(linkPath) → \(executable)")
            completion(nil)
        }
    }
}
