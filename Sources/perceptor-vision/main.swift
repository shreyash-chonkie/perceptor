import AVFoundation
import Foundation
import PerceptorCore

private enum CommandMode {
    case cameras
    case requestPermissions
    case check
    case enroll(samples: Int)
}

private struct ParsedArgs {
    let mode: CommandMode
    let configPath: String?
}

private func writeJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(value),
       let text = String(data: data, encoding: .utf8) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
}

private func parseArguments() -> ParsedArgs? {
    let args = Array(CommandLine.arguments.dropFirst())
    var mode: CommandMode?
    var samples = 5
    var configPath: String?

    var index = 0
    while index < args.count {
        let arg = args[index]
        switch arg {
        case "--cameras":
            mode = .cameras
            index += 1
        case "--request-permissions":
            mode = .requestPermissions
            index += 1
        case "--check":
            mode = .check
            index += 1
        case "--enroll":
            mode = .enroll(samples: samples)
            index += 1
        case "--samples":
            if index + 1 < args.count, let parsed = Int(args[index + 1]) {
                samples = max(1, min(15, parsed))
                if case .enroll = mode {
                    mode = .enroll(samples: samples)
                }
                index += 2
            } else {
                index += 1
            }
        case "--config":
            if index + 1 < args.count {
                configPath = args[index + 1]
                index += 2
            } else {
                index += 1
            }
        default:
            index += 1
        }
    }

    guard let resolvedMode = mode else {
        return nil
    }
    return ParsedArgs(mode: resolvedMode, configPath: configPath)
}

private func loadConfig(overridePath: String?) -> PerceptorConfig {
    if let path = overridePath {
        return PerceptorConfig.load(from: URL(fileURLWithPath: path))
    }
    return PerceptorConfig.load()
}

/// Checks camera authorization, prompting once if .notDetermined (only for explicit user actions).
private func ensureCameraAuthorized(timeoutSeconds: Double = 60.0) -> Bool {
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    switch status {
    case .authorized:
        return true
    case .notDetermined:
        let semaphore = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            granted = allowed
            semaphore.signal()
        }
        let waited = semaphore.wait(timeout: .now() + timeoutSeconds)
        return waited == .success && granted
    case .denied, .restricted:
        return false
    @unknown default:
        return false
    }
}

private func runCamerasCommand() -> Int32 {
    let response = CameraSelector.inspectCameras()
    writeJSON(response)
    return 0
}

private func runRequestPermissionsCommand() -> Int32 {
    let granted = ensureCameraAuthorized(timeoutSeconds: 60.0)
    let status = AVCaptureDevice.authorizationStatus(for: .video)
    let response = VisionPermissionResponse(
        authorized: granted && status == .authorized,
        status: status.rawValue
    )
    writeJSON(response)
    return 0
}

private func runCheckCommand(config: PerceptorConfig) -> Int32 {
    // Background --check MUST NEVER trigger a modal camera permission prompt mid-reading.
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        writeJSON(VisionCheckResponse(
            attending: false,
            signal: .cameraPermissionDenied,
            error: "Camera permission not granted.",
            metrics: nil
        ))
        return 0
    }

    let clamshell = HardwareProbe.readClamshellState()
    guard let camera = CameraSelector.selectCamera(clamshellState: clamshell) else {
        let isClamshellMode = clamshell.isClamshell || !clamshell.builtInDisplayOnline
        writeJSON(VisionCheckResponse(
            attending: false,
            signal: isClamshellMode ? .noCameraClamshell : .error,
            error: isClamshellMode
                ? "No wired external camera available in clamshell mode."
                : "No eligible physical camera found.",
            metrics: nil
        ))
        return 0
    }

    if camera.isInUseByAnotherApplication {
        writeJSON(VisionCheckResponse(
            attending: false,
            signal: .cameraInUse,
            error: "Camera '\(camera.localizedName)' is currently in use by another application.",
            metrics: nil
        ))
        return 0
    }

    var preloadedProfile: OwnerProfile?
    if config.ownerOnly {
        preloadedProfile = KeychainStore.loadOwnerProfile()
        if preloadedProfile == nil || (preloadedProfile?.templates.isEmpty ?? true) {
            writeJSON(VisionCheckResponse(
                attending: false,
                signal: .ownerNotEnrolled,
                error: "Owner-only mode is enabled, but no owner face profile is enrolled.",
                metrics: nil
            ))
            return 0
        }
    }

    do {
        let session = try LiveCaptureSession(device: camera)
        let response = AttentionAnalyzer.analyzeBlinkSafeCheck(
            session: session,
            cameraName: camera.localizedName,
            config: config,
            ownerProfile: preloadedProfile
        )
        writeJSON(response)
        return 0
    } catch {
        writeJSON(VisionCheckResponse(
            attending: false,
            signal: .error,
            error: error.localizedDescription,
            metrics: nil
        ))
        return 0
    }
}

private func runEnrollCommand(samples: Int, config: PerceptorConfig) -> Int32 {
    guard ensureCameraAuthorized(timeoutSeconds: 60.0) else {
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: 0,
            cameraName: nil,
            error: "Camera permission denied or restricted."
        ))
        return 0
    }

    let clamshell = HardwareProbe.readClamshellState()
    guard let camera = CameraSelector.selectCamera(clamshellState: clamshell) else {
        let isClamshellMode = clamshell.isClamshell || !clamshell.builtInDisplayOnline
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: 0,
            cameraName: nil,
            error: isClamshellMode
                ? "No wired external camera available in clamshell mode."
                : "No eligible physical camera found."
        ))
        return 0
    }

    if camera.isInUseByAnotherApplication {
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: 0,
            cameraName: camera.localizedName,
            error: "Camera '\(camera.localizedName)' is currently in use by another application."
        ))
        return 0
    }

    var templates: [[Float]] = []
    var lastFailureReasons: [String] = []
    let maxAttempts = samples + 4
    let timeoutSeconds = max(12.0, Double(maxAttempts) * 0.9 + 5.0)

    do {
        try SingleFrameCapture.captureSpacedFrames(
            device: camera,
            maxDeliveredFrames: maxAttempts,
            intervalSeconds: 0.7,
            hardTimeoutSeconds: timeoutSeconds
        ) { frame in
            let sample = AttentionAnalyzer.extractEnrollmentSample(frame: frame, config: config)
            if sample.accepted, let vector = sample.vector {
                templates.append(vector)
            } else if !sample.reasons.isEmpty {
                lastFailureReasons = sample.reasons
            }
            return templates.count < samples
        }
    } catch {
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: templates.count,
            cameraName: camera.localizedName,
            error: error.localizedDescription
        ))
        return 0
    }

    guard templates.count >= samples else {
        let detail = lastFailureReasons.isEmpty
            ? "Look directly at the screen in good lighting and try again."
            : "Last frame rejected (\(lastFailureReasons.joined(separator: ", ")))."
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: templates.count,
            cameraName: camera.localizedName,
            error: "Captured \(templates.count)/\(samples) clear face samples. \(detail)"
        ))
        return 0
    }

    let profile = OwnerProfile(
        version: 1,
        enrolledAt: Date(),
        templates: templates
    )

    do {
        try KeychainStore.saveOwnerProfile(profile)
    } catch {
        writeJSON(VisionEnrollResponse(
            success: false,
            sampleCount: templates.count,
            cameraName: camera.localizedName,
            error: "Failed to save owner profile: \(error.localizedDescription)"
        ))
        return 0
    }

    writeJSON(VisionEnrollResponse(
        success: true,
        sampleCount: templates.count,
        cameraName: camera.localizedName,
        error: nil
    ))
    return 0
}

// MARK: - Entry Point

guard let parsed = parseArguments() else {
    let usage = "Usage: perceptor-vision [--cameras | --request-permissions | --check | --enroll [--samples N]] [--config <path>]\n"
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}

let config = loadConfig(overridePath: parsed.configPath)

let exitCode: Int32
switch parsed.mode {
case .cameras:
    exitCode = runCamerasCommand()
case .requestPermissions:
    exitCode = runRequestPermissionsCommand()
case .check:
    exitCode = runCheckCommand(config: config)
case .enroll(let samples):
    exitCode = runEnrollCommand(samples: samples, config: config)
}

exit(exitCode)
