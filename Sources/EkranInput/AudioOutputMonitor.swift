import Foundation
import CoreAudio
import EkranCore

/// Tracks the system's default audio output device, so deciding whether the volume keys drive a display's DDC volume
/// never waits on CoreAudio IPC: the main thread reads the cached device when it rebuilds the media key routing
/// snapshot (see `onChange`), and the event tap only ever reads that snapshot.
///
/// The cache is refreshed by CoreAudio property listeners (default device / device list changes) and,
/// as a safety net, every few seconds. All CoreAudio calls run on a private utility queue.
final class AudioOutputMonitor {
    struct OutputDevice: Equatable {
        let id: AudioDeviceID
        let name: String
        let transportType: UInt32

        /// HDMI or DisplayPort audio — i.e. the sound goes to a display's speakers.
        var isDisplayAudio: Bool {
            transportType == kAudioDeviceTransportTypeHDMI || transportType == kAudioDeviceTransportTypeDisplayPort
        }

        var transportLabel: String {
            switch transportType {
            case kAudioDeviceTransportTypeHDMI: return "HDMI"
            case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
            case kAudioDeviceTransportTypeBuiltIn: return "built-in"
            case kAudioDeviceTransportTypeUSB: return "USB"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
            case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
            case kAudioDeviceTransportTypeAggregate: return "aggregate"
            case kAudioDeviceTransportTypeVirtual: return "virtual"
            default: return String(format: "0x%08X", transportType)
            }
        }
    }

    private static let refreshInterval: TimeInterval = 5

    private let queue = DispatchQueue(label: "app.ekran.input.audio-output", qos: .utility)
    private let lock = NSLock()
    /// Guarded by `lock` (written on `queue`, and on the main thread when observation stops; read anywhere).
    private var cachedDevice: OutputDevice?
    /// Guarded by `lock`.
    private var observing = false
    private var listener: AudioObjectPropertyListenerBlock?
    private var timer: DispatchSourceTimer?
    private var active = false

    /// Called on the main thread after the cached default output device changed. Set from the main thread.
    var onChange: (() -> Void)?

    deinit {
        setActive(false)
    }

    /// Latest known default output device (nil while inactive or when there is none). Thread-safe.
    var current: OutputDevice? {
        lock.lock()
        defer { lock.unlock() }
        return cachedDevice
    }

    /// Starts / stops observing. Idempotent. Call from the main thread.
    func setActive(_ newValue: Bool) {
        guard newValue != active else { return }
        active = newValue
        if newValue { startObserving() } else { stopObserving() }
    }

    /// Re-reads the default output device in the background.
    func refresh() {
        queue.async { [weak self] in self?.reload() }
    }

    // MARK: - Observation

    private static let observedSelectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDevices,
    ]

    private func startObserving() {
        lock.lock()
        observing = true
        lock.unlock()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reload()
        }
        listener = block
        for selector in Self.observedSelectors {
            var address = Self.address(selector)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            if status != noErr {
                Log.warning("input", "Could not observe audio output changes (selector \(selector), status \(status)); relying on polling")
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.refreshInterval, repeating: Self.refreshInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.reload() }
        timer.resume()
        self.timer = timer
        refresh()
    }

    private func stopObserving() {
        if let block = listener {
            for selector in Self.observedSelectors {
                var address = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
        }
        listener = nil
        timer?.cancel()
        timer = nil
        lock.lock()
        observing = false
        cachedDevice = nil
        lock.unlock()
    }

    /// Runs on `queue`.
    private func reload() {
        let device = Self.readDefaultOutputDevice()
        lock.lock()
        guard observing else {
            lock.unlock()
            return
        }
        let changed = device != cachedDevice
        cachedDevice = device
        lock.unlock()
        if changed {
            if let device {
                Log.debug("input", "Default audio output: \"\(device.name)\" (\(device.transportLabel))")
            } else {
                Log.debug("input", "No default audio output device")
            }
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
        }
    }

    // MARK: - CoreAudio reads

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func readDefaultOutputDevice() -> OutputDevice? {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return OutputDevice(id: deviceID, name: readName(deviceID) ?? "", transportType: readTransportType(deviceID) ?? 0)
    }

    private static func readTransportType(_ device: AudioDeviceID) -> UInt32? {
        var address = address(kAudioDevicePropertyTransportType)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func readName(_ device: AudioDeviceID) -> String? {
        var address = address(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    // MARK: - Display matching

    /// How well a display name matches an audio device name: 2 = equal, 1 = one contains the other, 0 = no match.
    /// Case and diacritic insensitive; very short names never match by containment.
    static func matchScore(deviceName: String, displayName: String) -> Int {
        let device = normalize(deviceName)
        let display = normalize(displayName)
        guard !device.isEmpty, !display.isEmpty else { return 0 }
        if device == display { return 2 }
        guard min(device.count, display.count) >= 3 else { return 0 }
        return device.contains(display) || display.contains(device) ? 1 : 0
    }

    private static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
