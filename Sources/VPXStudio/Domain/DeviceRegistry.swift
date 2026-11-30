import Foundation
import Observation

enum DeviceRole: String, CaseIterable, Identifiable {
    case primaryCamera
    case secondaryCamera
    case trackerOnly
    case monitorOnly

    var id: String { rawValue }
    var allowsVideo: Bool { self == .primaryCamera || self == .secondaryCamera }
    var allowsTracking: Bool { self != .monitorOnly }

    func supports(_ capabilities: Set<DeviceCapability>) -> Bool {
        if allowsVideo { return capabilities.contains(.video) }
        if self == .trackerOnly { return capabilities.contains(.pose) }
        return true
    }

    var localizationKey: LocalizationKey {
        switch self {
        case .primaryCamera: .primaryCamera
        case .secondaryCamera: .secondaryCamera
        case .trackerOnly: .trackerOnly
        case .monitorOnly: .monitorOnly
        }
    }
}

enum DeviceConnectionState: Equatable {
    case connecting
    case connected
    case disconnected
    case failed(String)
}

struct RegisteredDevice: Identifiable {
    let descriptor: DeviceDescriptor
    var role: DeviceRole
    var state: DeviceConnectionState

    var id: UUID { descriptor.id }
    var canSelectVideo: Bool { state == .connected && role.allowsVideo && descriptor.capabilities.contains(.video) }
}

/// Main-actor registry for all local, iPhone, and professional-device adapters.
/// Frame delivery remains in RealtimeCore; this type only owns control-plane state.
@MainActor @Observable
final class DeviceRegistry {
    private(set) var devices: [RegisteredDevice] = []

    func register(_ descriptor: DeviceDescriptor, role: DeviceRole) {
        let supportedRole = role.supports(descriptor.capabilities) ? role :
            descriptor.capabilities.contains(.pose) ? .trackerOnly : .monitorOnly
        if let index=devices.firstIndex(where: { $0.id == descriptor.id }) {
            let previous=devices[index]
            devices[index]=RegisteredDevice(descriptor: descriptor, role: previous.role.supports(descriptor.capabilities) ? previous.role : supportedRole, state: previous.state)
            return
        }
        devices.append(
            RegisteredDevice(
                descriptor: descriptor,
                role: supportedRole,
                state: .connecting
            )
        )
    }

    @discardableResult
    func setRole(_ role: DeviceRole, for id: UUID) -> Bool {
        guard let index = devices.firstIndex(where: { $0.id == id }),
              role.supports(devices[index].descriptor.capabilities),
              role != devices[index].role else { return false }
        devices[index].role = role
        return true
    }

    var preferredVideoSource: UUID? {
        devices.first { $0.canSelectVideo && $0.role == .primaryCamera }?.id ??
        devices.first(where: \.canSelectVideo)?.id
    }

    func updateState(for id: UUID, to state: DeviceConnectionState) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].state = state
    }

    func remove(_ id: UUID) {
        devices.removeAll { $0.id == id }
    }

    func containsConnectedVideoDevice(named name: String) -> Bool {
        devices.contains {
            $0.descriptor.displayName == name
                && $0.descriptor.capabilities.contains(.video)
                && $0.state == .connected
        }
    }
}
