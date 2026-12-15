import Foundation
import CoreGraphics
import CryptoKit

// MARK: - Virtual screens

public struct ResolutionSize: Codable, Hashable, Sendable, Identifiable, Comparable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
    public var id: String { "\(width)x\(height)" }
    public var label: String { "\(width) × \(height)" }
    public static func < (a: ResolutionSize, b: ResolutionSize) -> Bool { a.width * a.height < b.width * b.height }
}

/// Persisted definition of a virtual screen (stored in AppSettings.virtualScreens).
public struct VirtualScreenConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Aspect ratio used to generate the mode ladder (e.g. 16:9).
    public var aspectWidth: Int
    public var aspectHeight: Int
    /// Largest resolution offered, in POINTS (HiDPI doubles the backing pixels).
    public var maxWidth: Int
    public var maxHeight: Int
    /// Resolution selected when the screen connects, in POINTS (nil = largest).
    public var defaultWidth: Int?
    public var defaultHeight: Int?
    /// Offer 2x HiDPI modes.
    public var hiDPI: Bool
    public var refreshRate: Double
    /// Reported physical diagonal (drives DPI / "looks like" defaults).
    public var diagonalInches: Double
    /// Extra resolutions (POINTS) besides the generated ladder.
    public var customResolutions: [ResolutionSize]
    /// Generate a ladder of resolutions in the same aspect ratio (otherwise only max + custom).
    public var generateModeLadder: Bool
    public var serialNumber: UInt32
    public var connectOnLaunch: Bool
    /// Internal helper created for HiDPI mirroring of a physical display (hidden from the virtual screen list).
    public var isHiDPIMirrorHelper: Bool
    /// For HiDPI helpers: the physical display it serves.
    public var helperForDisplay: DisplayKey?

    public init(id: UUID = UUID(), name: String = "Virtual Screen", aspectWidth: Int = 16, aspectHeight: Int = 9,
                maxWidth: Int = 3840, maxHeight: Int = 2160, defaultWidth: Int? = 1920, defaultHeight: Int? = 1080,
                hiDPI: Bool = true, refreshRate: Double = 60, diagonalInches: Double = 27,
                customResolutions: [ResolutionSize] = [], generateModeLadder: Bool = true,
                serialNumber: UInt32 = UInt32.random(in: 0x1000...0xFFFF_FFF0), connectOnLaunch: Bool = false,
                isHiDPIMirrorHelper: Bool = false, helperForDisplay: DisplayKey? = nil) {
        self.id = id
        self.name = name
        self.aspectWidth = aspectWidth
        self.aspectHeight = aspectHeight
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.defaultWidth = defaultWidth
        self.defaultHeight = defaultHeight
        self.hiDPI = hiDPI
        self.refreshRate = refreshRate
        self.diagonalInches = diagonalInches
        self.customResolutions = customResolutions
        self.generateModeLadder = generateModeLadder
        self.serialNumber = serialNumber
        self.connectOnLaunch = connectOnLaunch
        self.isHiDPIMirrorHelper = isHiDPIMirrorHelper
        self.helperForDisplay = helperForDisplay
    }

    public var aspectLabel: String { "\(aspectWidth):\(aspectHeight)" }

    /// Common presets offered by "New Virtual Screen".
    public static let templates: [VirtualScreenConfig] = [
        VirtualScreenConfig(name: "16:9 (4K HiDPI)", aspectWidth: 16, aspectHeight: 9, maxWidth: 3840, maxHeight: 2160, defaultWidth: 1920, defaultHeight: 1080),
        VirtualScreenConfig(name: "16:10 (MacBook-like)", aspectWidth: 16, aspectHeight: 10, maxWidth: 3456, maxHeight: 2160, defaultWidth: 1728, defaultHeight: 1080),
        VirtualScreenConfig(name: "21:9 Ultrawide", aspectWidth: 21, aspectHeight: 9, maxWidth: 3440, maxHeight: 1440, defaultWidth: 3440, defaultHeight: 1440, hiDPI: false, diagonalInches: 34),
        VirtualScreenConfig(name: "32:9 Super Ultrawide", aspectWidth: 32, aspectHeight: 9, maxWidth: 5120, maxHeight: 1440, defaultWidth: 5120, defaultHeight: 1440, hiDPI: false, diagonalInches: 49),
        VirtualScreenConfig(name: "4:3", aspectWidth: 4, aspectHeight: 3, maxWidth: 2048, maxHeight: 1536, defaultWidth: 1600, defaultHeight: 1200, diagonalInches: 20),
        VirtualScreenConfig(name: "9:16 Portrait", aspectWidth: 9, aspectHeight: 16, maxWidth: 2160, maxHeight: 3840, defaultWidth: 1080, defaultHeight: 1920, diagonalInches: 27),
    ]
}

/// HiDPI-by-mirroring for a physical display: a helper virtual screen with 2x modes becomes the mirror
/// master and the physical display mirrors it (macOS renders at 2x and scales down → crisp "Retina" text).
public struct HiDPIMirrorConfig: Codable, Hashable, Sendable {
    public var enabled: Bool
    /// Desired "looks like" resolution in points (nil = the physical display's native resolution).
    public var width: Int?
    public var height: Int?
    public var helperVirtualScreenID: UUID?

    public init(enabled: Bool = true, width: Int? = nil, height: Int? = nil, helperVirtualScreenID: UUID? = nil) {
        self.enabled = enabled
        self.width = width
        self.height = height
        self.helperVirtualScreenID = helperVirtualScreenID
    }
}

// MARK: - Picture in Picture / Streaming

/// Normalized rectangle (0...1) used for cropping a stream.
public struct NormalizedRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    public static let full = NormalizedRect()
    public var isFull: Bool { x <= 0.0001 && y <= 0.0001 && width >= 0.9999 && height >= 0.9999 }
}

public struct PIPOptions: Codable, Hashable, Sendable {
    public var frameRate: Int
    public var showsCursor: Bool
    public var alwaysOnTop: Bool
    public var opacity: Double
    public var clickThrough: Bool
    public var keepAspectRatio: Bool
    public var borderless: Bool
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    /// 0, 90, 180, 270
    public var rotation: Int
    public var crop: NormalizedRect
    public var showOnAllSpaces: Bool
    /// Capture at the source's native pixel size (sharper, more GPU) instead of the window size.
    public var captureAtNativeResolution: Bool
    /// Initial window size as a fraction of the source size (PIP only).
    public var initialScale: Double

    public init(frameRate: Int = 60, showsCursor: Bool = true, alwaysOnTop: Bool = true, opacity: Double = 1,
                clickThrough: Bool = false, keepAspectRatio: Bool = true, borderless: Bool = false,
                flipHorizontal: Bool = false, flipVertical: Bool = false, rotation: Int = 0, crop: NormalizedRect = .full,
                showOnAllSpaces: Bool = true, captureAtNativeResolution: Bool = true, initialScale: Double = 0.3) {
        self.frameRate = frameRate
        self.showsCursor = showsCursor
        self.alwaysOnTop = alwaysOnTop
        self.opacity = opacity
        self.clickThrough = clickThrough
        self.keepAspectRatio = keepAspectRatio
        self.borderless = borderless
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.rotation = rotation
        self.crop = crop
        self.showOnAllSpaces = showOnAllSpaces
        self.captureAtNativeResolution = captureAtNativeResolution
        self.initialScale = initialScale
    }
}

/// A running PIP window or full-screen stream ("teleport" a display onto another display).
public struct StreamSessionInfo: Identifiable, Hashable, Sendable {
    public var id: UUID
    /// The captured display — always the CAPTURE source: a mirrored panel (incl. a HiDPI-mirrored one) is
    /// canonicalized to its mirror master / helper. For window sessions: the display the window was on when started.
    public var sourceDisplayID: DisplayID
    /// nil = floating PIP window; otherwise the display covered by a full-screen stream.
    public var targetDisplayID: DisplayID?
    public var options: PIPOptions
    /// Frames are flowing (running, or restarting after an interruption).
    public var isRunning: Bool
    /// The session exists and has not ended: starting (window open, capture not started yet), running or restarting.
    /// Duplicate checks and toggles use this ("is there a PIP of X?"); `isRunning` only says frames are flowing.
    public var isLive: Bool
    public var measuredFPS: Double?
    public var error: String?
    /// Set for single-window PIP sessions (CGWindowID of the captured window).
    public var sourceWindowID: UInt32?
    /// Window sessions: "App — Window title"; display sessions: nil (use the display name).
    public var sourceTitle: String?

    /// `isLive` defaults to `isRunning`; StreamService passes it explicitly (true while starting).
    public init(id: UUID = UUID(), sourceDisplayID: DisplayID, targetDisplayID: DisplayID? = nil, options: PIPOptions = PIPOptions(),
                isRunning: Bool = false, measuredFPS: Double? = nil, error: String? = nil, sourceWindowID: UInt32? = nil,
                sourceTitle: String? = nil, isLive: Bool? = nil) {
        self.isLive = isLive ?? isRunning
        self.id = id
        self.sourceDisplayID = sourceDisplayID
        self.targetDisplayID = targetDisplayID
        self.options = options
        self.isRunning = isRunning
        self.measuredFPS = measuredFPS
        self.error = error
        self.sourceWindowID = sourceWindowID
        self.sourceTitle = sourceTitle
    }

    public var isPIP: Bool { targetDisplayID == nil }
    public var isWindowSession: Bool { sourceWindowID != nil }
}

/// What StreamServicing.togglePIP(source:) did.
public enum PIPToggleOutcome: String, Hashable, Sendable {
    /// A new PIP session was created (it may still be connecting).
    case started
    /// A live PIP of the source (starting, running or restarting) was stopped.
    case stopped
    /// Nothing was live and starting a new session failed (the error is reported to AppState).
    case failed
}

/// An on-screen window that can be shown in a single-window Picture in Picture (StreamServicing.listCapturableWindows).
public struct CapturableWindowInfo: Identifiable, Hashable, Sendable {
    public var windowID: UInt32
    public var title: String
    public var appName: String
    public var bundleID: String?
    /// Global CG coordinates (points, top-left origin).
    public var frame: CGRect
    public var id: UInt32 { windowID }

    public init(windowID: UInt32, title: String, appName: String, bundleID: String?, frame: CGRect) {
        self.windowID = windowID
        self.title = title
        self.appName = appName
        self.bundleID = bundleID
        self.frame = frame
    }

    /// "App — Title" (or just the app name for untitled windows).
    public var displayName: String { title.isEmpty ? appName : "\(appName) — \(title)" }
}

// MARK: - Presets & automation

public struct PointSpec: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
    public init(_ p: CGPoint) {
        x = p.x
        y = p.y
    }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

/// Saved state of one display inside a ConfigurationPreset. nil fields are not touched when applying.
public struct DisplaySnapshot: Codable, Hashable, Sendable {
    public var name: String?
    public var mode: DisplayModeSpec?
    public var origin: PointSpec?
    public var rotation: Int?
    public var mirrorOf: DisplayKey?
    public var brightness: Double?
    public var contrast: Double?
    public var colorAdjustment: ColorAdjustment?
    public var colorProfilePath: String?
    public var hdrEnabled: Bool?
    /// false = soft-disconnect this display when applying.
    public var connected: Bool?
    public var hiDPIMirror: HiDPIMirrorConfig?

    public init(name: String? = nil, mode: DisplayModeSpec? = nil, origin: PointSpec? = nil, rotation: Int? = nil,
                mirrorOf: DisplayKey? = nil, brightness: Double? = nil, contrast: Double? = nil,
                colorAdjustment: ColorAdjustment? = nil, colorProfilePath: String? = nil, hdrEnabled: Bool? = nil,
                connected: Bool? = nil, hiDPIMirror: HiDPIMirrorConfig? = nil) {
        self.name = name
        self.mode = mode
        self.origin = origin
        self.rotation = rotation
        self.mirrorOf = mirrorOf
        self.brightness = brightness
        self.contrast = contrast
        self.colorAdjustment = colorAdjustment
        self.colorProfilePath = colorProfilePath
        self.hdrEnabled = hdrEnabled
        self.connected = connected
        self.hiDPIMirror = hiDPIMirror
    }
}

/// A named snapshot of the whole display setup ("Desk", "Presentation", "Gaming"…).
public struct ConfigurationPreset: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var displays: [DisplayKey: DisplaySnapshot]
    public var mainDisplay: DisplayKey?
    /// Virtual screens to have connected (others are disconnected) — nil = leave as is.
    public var connectedVirtualScreens: [UUID]?
    /// Apply only the parts the user chose.
    public var includesModes: Bool
    public var includesArrangement: Bool
    public var includesBrightness: Bool
    public var includesColor: Bool
    public var includesConnections: Bool

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), displays: [DisplayKey: DisplaySnapshot] = [:],
                mainDisplay: DisplayKey? = nil, connectedVirtualScreens: [UUID]? = nil, includesModes: Bool = true,
                includesArrangement: Bool = true, includesBrightness: Bool = true, includesColor: Bool = true,
                includesConnections: Bool = false) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.displays = displays
        self.mainDisplay = mainDisplay
        self.connectedVirtualScreens = connectedVirtualScreens
        self.includesModes = includesModes
        self.includesArrangement = includesArrangement
        self.includesBrightness = includesBrightness
        self.includesColor = includesColor
        self.includesConnections = includesConnections
    }
}

public enum RuleTrigger: Codable, Hashable, Sendable {
    /// nil = any display.
    case displayConnected(DisplayKey?)
    case displayDisconnected(DisplayKey?)
    case appLaunched
    case systemWoke
    /// Number of physical (non-virtual) displays becomes exactly n.
    case displayCountIs(Int)

    public var label: String {
        switch self {
        case .displayConnected(let k): return k == nil ? "Any display connects" : "Display connects"
        case .displayDisconnected(let k): return k == nil ? "Any display disconnects" : "Display disconnects"
        case .appLaunched: return "Ekran launches"
        case .systemWoke: return "Mac wakes from sleep"
        case .displayCountIs(let n): return "Display count becomes \(n)"
        }
    }
}

public enum RuleAction: Codable, Hashable, Sendable {
    case applyPreset(UUID)
    case disconnectDisplay(DisplayKey)
    case reconnectDisplay(DisplayKey)
    case reconnectAllDisplays
    case setMainDisplay(DisplayKey)
    case connectVirtualScreen(UUID)
    case disconnectVirtualScreen(UUID)
    case setBrightness(DisplayKey?, Double)
    case startPIP(DisplayKey)
    case mirror(DisplayKey, of: DisplayKey)
    case stopMirroring(DisplayKey)
    case enableHiDPIMirror(DisplayKey)
    case setMode(DisplayKey, DisplayModeSpec)

    public var label: String {
        switch self {
        case .applyPreset: return "Apply preset"
        case .disconnectDisplay: return "Disconnect display"
        case .reconnectDisplay: return "Reconnect display"
        case .reconnectAllDisplays: return "Reconnect all displays"
        case .setMainDisplay: return "Set main display"
        case .connectVirtualScreen: return "Connect virtual screen"
        case .disconnectVirtualScreen: return "Disconnect virtual screen"
        case .setBrightness(_, let v): return "Set brightness to \(Int(v * 100))%"
        case .startPIP: return "Start Picture in Picture"
        case .mirror: return "Mirror display"
        case .stopMirroring: return "Stop mirroring"
        case .enableHiDPIMirror: return "Enable HiDPI"
        case .setMode(_, let spec): return "Set resolution \(spec.label)"
        }
    }
}

public struct AutomationRule: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var trigger: RuleTrigger
    public var actions: [RuleAction]
    /// Seconds to wait after the trigger before running actions (displays need time to settle).
    public var delay: Double

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, trigger: RuleTrigger, actions: [RuleAction], delay: Double = 1.5) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.trigger = trigger
        self.actions = actions
        self.delay = delay
    }
}

// MARK: - Display overrides (system plist)

public struct OverrideOptions: Codable, Hashable, Sendable {
    /// "Looks like" HiDPI resolutions (points) to add via scale-resolutions.
    public var hiDPIResolutions: [ResolutionSize]
    /// Override the display name.
    public var displayName: String?
    public init(hiDPIResolutions: [ResolutionSize] = [], displayName: String? = nil) {
        self.hiDPIResolutions = hiDPIResolutions
        self.displayName = displayName
    }
}

public enum OverrideStatus: Hashable, Sendable {
    case notInstalled
    case installed(path: String, resolutions: [ResolutionSize])
    case unsupported(reason: String)
}

// MARK: - Commands (CLI / URL scheme / distributed notifications)

/// A command for the running app. CLI: `Ekran <verb> [positional…] [--key=value…]`;
/// URL: `ekran://<verb>?key=value&…`. See AutomationServicing.execute.
public struct CommandRequest: Codable, Hashable, Sendable {
    public var id: UUID
    public var verb: String
    public var positional: [String]
    public var options: [String: String]

    public init(id: UUID = UUID(), verb: String, positional: [String] = [], options: [String: String] = [:]) {
        self.id = id
        self.verb = verb
        self.positional = positional
        self.options = options
    }

    /// Parses CLI arguments (excluding the executable): `set --display=main --brightness=50`.
    /// The verb is the first argument that is not a flag, so leading options work (`--json list`). With flags only,
    /// `--help`/`-h` map to the verb "help" and `--version`/`-v`/`-V` to "version" while keeping the remaining flags
    /// (so `--help --json` and `--version --json` keep `--json`, and unknown flags are still caught); anything else
    /// returns nil.
    public static func parse(arguments: [String]) -> CommandRequest? {
        func isFlag(_ arg: String) -> Bool {
            arg.hasPrefix("--") || (arg.hasPrefix("-") && arg.count > 1 && arg.dropFirst().first?.isLetter == true)
        }
        let verb: String
        var rest = arguments
        if let verbIndex = arguments.firstIndex(where: { !isFlag($0) }) {
            verb = arguments[verbIndex]
            rest.remove(at: verbIndex)
        } else if let helpIndex = arguments.firstIndex(where: { ["--help", "-h"].contains($0) }) {
            verb = "help"
            rest.remove(at: helpIndex)
        } else if let versionIndex = arguments.firstIndex(where: { ["--version", "-v", "-V"].contains($0) }) {
            verb = "version"
            rest.remove(at: versionIndex)
        } else {
            return nil
        }
        var positional: [String] = []
        var options: [String: String] = [:]
        for arg in rest {
            if isFlag(arg) {
                let body = arg.drop(while: { $0 == "-" })
                if let eq = body.firstIndex(of: "=") {
                    options[String(body[..<eq]).lowercased()] = String(body[body.index(after: eq)...])
                } else {
                    options[String(body).lowercased()] = "true"
                }
            } else {
                positional.append(arg)
            }
        }
        return CommandRequest(verb: verb.lowercased(), positional: positional, options: options)
    }

    /// Parses `ekran://verb/positional?key=value`.
    public static func parse(url: URL) -> CommandRequest? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = comps.host, !host.isEmpty else { return nil }
        var options: [String: String] = [:]
        for item in comps.queryItems ?? [] { options[item.name.lowercased()] = item.value ?? "true" }
        let positional = comps.path.split(separator: "/").map(String.init)
        return CommandRequest(verb: host.lowercased(), positional: positional, options: options)
    }
}

public struct CommandResponse: Codable, Hashable, Sendable {
    public var id: UUID
    public var ok: Bool
    public var output: String
    public var error: String?

    public init(id: UUID, ok: Bool, output: String = "", error: String? = nil) {
        self.id = id
        self.ok = ok
        self.output = output
        self.error = error
    }
}

public enum CommandBridge {
    /// Distributed notification the CLI posts (object = sealed request, see `sealRequest`).
    public static let requestNotification = Notification.Name("app.ekran.command.request")
    /// Distributed notification the app posts back (object = sealed response, see `sealResponse`).
    public static let responseNotification = Notification.Name("app.ekran.command.response")
    public static let urlScheme = "ekran"

    // Distributed notifications are visible to (and can be posted by) every process of every user session, including
    // sandboxed apps. Requests and responses therefore travel sealed with AES-GCM under a 256-bit key that only this
    // user can read (~/Library/Application Support/Ekran/cli.key, mode 0600, outside every app sandbox container).
    // A request older than `maximumRequestAge` is rejected. Within one app launch, per-id de-duplication answers a
    // repeated request from cache instead of running it again; the app replaces the key at every launch
    // (`rotateKey`), so requests sealed for an earlier launch no longer open at all.

    /// How long a sealed request stays valid.
    public static let maximumRequestAge: TimeInterval = 120

    public static var keyFileURL: URL { AppPaths.file("cli.key") }

    /// App side: loads the key, creating it (0600) atomically when missing or unsafe. nil if it cannot be created.
    public static func prepareKey() -> SymmetricKey? {
        if let key = loadKey() { return key }
        return writeNewKeyAtomically()
    }

    /// App side, once per launch (before the bridge starts listening): atomically replaces the key with a fresh one,
    /// so requests sealed for an earlier launch, possibly recorded by another process, can no longer be opened. A CLI
    /// waiting for an answer re-reads the key and notices the change. nil if the new key cannot be written or swapped
    /// in (never falls back to an existing key on disk).
    public static func rotateKey() -> SymmetricKey? {
        writeNewKeyAtomically()
    }

    /// Writes a new 256-bit key to a unique sibling 0600 temp file, fsyncs and closes it, then atomically renames it
    /// onto `cli.key`. Unlinks the temp file and returns nil on any failure so readers never see a missing or partial
    /// key file and rotation can never silently reuse an old key.
    private static func writeNewKeyAtomically() -> SymmetricKey? {
        let dir = AppPaths.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetPath = keyFileURL.path
        let tempPath = dir.appendingPathComponent(".cli.key.\(getpid()).\(UUID().uuidString)").path
        let key = SymmetricKey(size: .bits256)

        // O_EXCL | O_NOFOLLOW | O_CLOEXEC with mode 0600 so the key is never readable by anyone else.
        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return nil }

        func abortOpen() -> SymmetricKey? {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tempPath)
            return nil
        }

        // Guard against an unusual umask without ever exposing group/other bits.
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else { return abortOpen() }

        let writtenAll = key.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var written = 0
            while written < buffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), buffer.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        guard writtenAll else { return abortOpen() }

        var syncResult: Int32
        repeat {
            syncResult = Darwin.fsync(fd)
        } while syncResult < 0 && errno == EINTR
        guard syncResult == 0 else { return abortOpen() }

        guard Darwin.close(fd) == 0 else {
            _ = Darwin.unlink(tempPath)
            return nil
        }

        guard Darwin.rename(tempPath, targetPath) == 0 else {
            _ = Darwin.unlink(tempPath)
            return nil
        }

        // Best-effort parent directory fsync for directory-entry durability.
        let dirFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
        return key
    }

    /// Loads the key if the file exists, belongs to this user and is not readable by anyone else.
    public static func loadKey() -> SymmetricKey? {
        let url = keyFileURL
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let owner = attributes[.ownerAccountID] as? NSNumber, owner.uint32Value == getuid(),
              let permissions = attributes[.posixPermissions] as? NSNumber, permissions.int16Value & 0o077 == 0,
              let data = try? Data(contentsOf: url), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    private struct RequestEnvelope: Codable {
        var sentAt: Date
        var request: CommandRequest
    }

    public static func sealRequest(_ request: CommandRequest, key: SymmetricKey) -> String? {
        seal(RequestEnvelope(sentAt: Date(), request: request), key: key)
    }

    /// nil when the payload is not authentic (wrong key / tampered) or the request is stale.
    public static func openRequest(_ sealed: String, key: SymmetricKey) -> CommandRequest? {
        guard let envelope = open(RequestEnvelope.self, from: sealed, key: key) else { return nil }
        let age = Date().timeIntervalSince(envelope.sentAt)
        guard age < maximumRequestAge, age > -30 else { return nil }
        return envelope.request
    }

    public static func sealResponse(_ response: CommandResponse, key: SymmetricKey) -> String? {
        seal(response, key: key)
    }

    public static func openResponse(_ sealed: String, key: SymmetricKey) -> CommandResponse? {
        open(CommandResponse.self, from: sealed, key: key)
    }

    private static func seal<T: Encodable>(_ value: T, key: SymmetricKey) -> String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(value),
              let box = try? AES.GCM.seal(data, using: key), let combined = box.combined else { return nil }
        return combined.base64EncodedString()
    }

    private static func open<T: Decodable>(_ type: T.Type, from string: String, key: SymmetricKey) -> T? {
        guard let combined = Data(base64Encoded: string),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let data = try? AES.GCM.open(box, using: key) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(T.self, from: data)
    }
}
