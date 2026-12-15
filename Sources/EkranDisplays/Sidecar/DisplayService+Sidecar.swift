import AppKit
import EkranCore
import EkranPrivate

extension DisplayService {
    /// Distributed notifications posted by SidecarCore when devices appear, disappear, connect or disconnect.
    static let sidecarNotificationNames = [
        "SidecarDisplayManagerConnectedDevicesChangedNotification",
        "SidecarDevicesChangedNotification",
    ]

    func scheduleSidecarRefresh() {
        sidecarDebouncer.call { [weak self] in self?.refreshSidecarDevices() }
    }

    public func refreshSidecarDevices() {
        MainThread.run {
            let devices = Self.currentSidecarDevices()
            AppState.shared.mutate { state in
                guard state.sidecarDevices != devices else { return }
                state.sidecarDevices = devices
            }
            Log.debug(Self.category, "Sidecar devices: \(devices.isEmpty ? "none" : devices.map { "\($0.name)\($0.isConnected ? " (connected)" : "")" }.joined(separator: ", "))")
        }
    }

    public func connectSidecar(_ deviceID: String, completion: @escaping (Error?) -> Void) {
        performSidecar(deviceID, connect: true, completion: completion)
    }

    public func disconnectSidecar(_ deviceID: String, completion: @escaping (Error?) -> Void) {
        performSidecar(deviceID, connect: false, completion: completion)
    }

    // MARK: - Private

    /// Main thread only.
    private static func currentSidecarDevices() -> [SidecarDeviceInfo] {
        guard EKSidecarAvailable() else { return [] }
        let devices = (EKSidecarCopyDevices() ?? []).compactMap { entry -> SidecarDeviceInfo? in
            guard let identifier = Value.string(entry["identifier"]) else { return nil }
            return SidecarDeviceInfo(id: identifier,
                                     name: Value.string(entry["name"]) ?? "iPad",
                                     model: Value.string(entry["model"]),
                                     isConnected: Value.bool(entry["isConnected"]))
        }
        return devices.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func performSidecar(_ deviceID: String, connect: Bool, completion: @escaping (Error?) -> Void) {
        MainThread.run { [weak self] in
            guard let self else { return }
            guard EKSidecarAvailable() else {
                completion(EkranError("Sidecar is not available on this Mac."))
                return
            }
            let devices = Self.currentSidecarDevices()
            guard let device = devices.first(where: { $0.id == deviceID }) else {
                self.refreshSidecarDevices()
                completion(EkranError("The iPad is no longer available for Sidecar. Make sure it is nearby, unlocked and signed in to the same Apple Account."))
                return
            }
            if device.isConnected == connect {
                completion(nil)
                return
            }
            let action = connect ? "Connecting to" : "Disconnecting from"
            Log.info(Self.category, "\(action) Sidecar device \(device.name)")
            let finish: (Error?) -> Void = { [weak self] error in
                MainThread.run {
                    let wrapped = error.map { error -> Error in
                        let reason = (error as NSError).localizedDescription
                        let message = connect ? "Could not connect to \(device.name): \(reason)"
                                              : "Could not disconnect from \(device.name): \(reason)"
                        Log.error(Self.category, message)
                        return EkranError(message)
                    }
                    if wrapped == nil {
                        Log.info(Self.category, "\(connect ? "Connected to" : "Disconnected from") Sidecar device \(device.name)")
                    }
                    self?.refreshSidecarDevices()
                    self?.scheduleRefresh(reason: "Sidecar \(connect ? "connect" : "disconnect")")
                    completion(wrapped)
                }
            }
            if connect {
                EKSidecarConnect(deviceID) { error in finish(error) }
            } else {
                EKSidecarDisconnect(deviceID) { error in finish(error) }
            }
        }
    }
}
