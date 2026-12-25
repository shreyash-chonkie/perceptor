import AVFoundation
import Foundation
import PerceptorCore

enum CameraSelector {
    // Physical transport FourCC whitelist (macOS 26.6.2 verified):
    // Built-in: 'bltn' (0x626C746E)
    // Wired external: 'usb ', 'pci ', 'thun', 'hdmi', 'dprt'
    // Strictly rejected: 'othr' (0x6F746872 — Continuity Camera, Desk View, virtual cameras)
    private static let builtInTransport: Int32 = 0x626C746E // 'bltn'
    private static let otherTransport: Int32 = 0x6F746872   // 'othr'
    private static let wiredExternalTransports: Set<Int32> = [
        0x75736220, // 'usb '
        0x70636920, // 'pci '
        0x7468756E, // 'thun'
        0x68646D69, // 'hdmi'
        0x64707274  // 'dprt'
    ]

    static func fourCCString(_ transportType: Int32) -> String {
        let code = UInt32(bitPattern: transportType)
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        if let ascii = String(bytes: bytes, encoding: .ascii) {
            return ascii.trimmingCharacters(in: .whitespaces)
        }
        return String(format: "0x%08X", code)
    }

    /// Returns true if the device is a verified local physical camera (never Continuity, Desk View, or virtual).
    static func isPhysicalCamera(_ device: AVCaptureDevice) -> Bool {
        guard device.isConnected else { return false }
        if device.isContinuityCamera { return false }
        if device.deviceType == .deskViewCamera { return false }

        let modelLower = device.modelID.lowercased()
        if modelLower.hasPrefix("iphone") || modelLower.hasPrefix("ipad") {
            return false
        }

        let transport = device.transportType
        if transport == otherTransport {
            return false
        }

        switch device.deviceType {
        case .builtInWideAngleCamera:
            return transport == builtInTransport
        case .external:
            return wiredExternalTransports.contains(transport)
        default:
            return false
        }
    }

    /// Discovers all connected local physical cameras without opening any camera or triggering TCC.
    static func discoverPhysicalDevices() -> [AVCaptureDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.filter { isPhysicalCamera($0) }
    }

    /// Deterministically selects the best active physical camera for the current lid/clamshell mode.
    /// Never falls back to AVCaptureDevice.default(for: .video).
    static func selectCamera(clamshellState: ClamshellState = HardwareProbe.readClamshellState()) -> AVCaptureDevice? {
        let eligible = discoverPhysicalDevices().filter { !$0.isSuspended }
        guard !eligible.isEmpty else { return nil }

        let builtInCandidates = eligible.filter { $0.deviceType == .builtInWideAngleCamera }
        let externalCandidates = eligible.filter { $0.deviceType == .external }

        func pickBest(from list: [AVCaptureDevice]) -> AVCaptureDevice? {
            list.first(where: { !$0.isInUseByAnotherApplication }) ?? list.first
        }

        // Lid open with built-in display online: prefer built-in camera, fallback to wired external.
        if !clamshellState.isClamshell && clamshellState.builtInDisplayOnline {
            if let builtIn = pickBest(from: builtInCandidates) {
                return builtIn
            }
            return pickBest(from: externalCandidates)
        }

        // Clamshell mode (or built-in display offline): wired external camera only.
        return pickBest(from: externalCandidates)
    }

    static func cameraInfo(for device: AVCaptureDevice) -> PhysicalCameraInfo {
        PhysicalCameraInfo(
            id: device.uniqueID,
            name: device.localizedName,
            transport: fourCCString(device.transportType),
            isBuiltIn: device.deviceType == .builtInWideAngleCamera,
            isSuspended: device.isSuspended,
            isInUse: device.isInUseByAnotherApplication
        )
    }

    /// Metadata-only camera inspection. Never opens any capture session or triggers a TCC prompt.
    static func inspectCameras() -> VisionCamerasResponse {
        let clamshell = HardwareProbe.readClamshellState()
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video).rawValue
        let physicalDevices = discoverPhysicalDevices()
        let selected = selectCamera(clamshellState: clamshell)

        return VisionCamerasResponse(
            clamshell: clamshell.isClamshell,
            builtInDisplayOnline: clamshell.builtInDisplayOnline,
            authorizationStatus: authStatus,
            selectedCamera: selected.map { cameraInfo(for: $0) },
            allPhysicalCameras: physicalDevices.map { cameraInfo(for: $0) }
        )
    }
}
