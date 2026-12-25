import CoreGraphics
import Darwin
import Foundation
import IOKit
import MachO
import PerceptorCore

private let launchAgentLabel = "com.shreyash.perceptor"

private var launchAgentPlistURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        .appendingPathComponent("\(launchAgentLabel).plist")
}

// MARK: - Main Dispatch

func main() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printUsage()
        return 0
    }

    switch command {
    case "-h", "--help", "help":
        printUsage()
        return 0
    case "setup":
        return runSetup()
    case "doctor":
        return runDoctor()
    case "check":
        let json = args.dropFirst().contains("--json")
        return runCheck(json: json)
    case "enroll":
        return runEnroll(args: Array(args.dropFirst()))
    case "unenroll":
        return runUnenroll()
    case "status":
        return runStatus()
    case "config":
        return runConfig(args: Array(args.dropFirst()))
    case "install":
        return runInstall()
    case "uninstall":
        return runUninstall()
    default:
        fputs("Unknown command: \(command)\n\n", stderr)
        printUsage()
        return 1
    }
}

private func printUsage() {
    print("""
    perceptor — 100% local attention & presence service for Apple Silicon Macs

    USAGE:
      perceptor <command> [options]

    COMMANDS:
      setup                         Request camera permission upfront and verify readiness
      doctor                        Live hardware, display, SPU, camera & enrollment diagnostics
      check [--json]                Run one full attention check pipeline immediately
      enroll [--samples N]          Enroll your face locally (default: 5 samples; 0600 file, zero photos saved)
      unenroll                      Delete enrolled face vectors from local storage
      status                        Show current config, enrollment, and Perceptor.app / LaunchAgent state
      config [options]              View or update ~/Library/Application Support/Perceptor/config.json
        --owner-only on|off         Require enrolled owner match ("Detect Me")
        --camera on|off             Enable/disable camera fallback (off = strict Sensors-Only mode)
        --audio-guard on|off        Keep awake while audio output is actively playing
        --pause / --resume          Pause or resume background monitoring
      install                       Install & start LaunchAgent (~/Library/LaunchAgents/\(launchAgentLabel).plist)
      uninstall                     Stop & remove LaunchAgent
      help, --help, -h              Show this help message
    """)
}

// MARK: - Setup

private func runSetup() -> Int32 {
    print("Perceptor Upfront Setup")
    print("=======================")
    let runner = VisionRunner()

    guard let initialCams = runner.queryCameras() else {
        fputs("ERROR: Could not locate perceptor-vision helper. Build first with `make app`.\n", stderr)
        return 1
    }

    var authStatus = initialCams.authorizationStatus
    if authStatus == 0 {
        print("Requesting camera permission upfront (so Perceptor never interrupts you mid-reading)...")
        fflush(stdout)
        if let perm = runner.requestCameraPermission(timeoutSeconds: 60.0) {
            authStatus = perm.status
        } else {
            fputs("ERROR: Camera permission request timed out or failed.\n", stderr)
            return 1
        }
    }

    print("  Camera Permission   : \(formatAuthStatus(authStatus))")
    if let cam = initialCams.selectedCamera {
        print("  Selected Camera     : \(cam.name) [transport='\(cam.transport)']")
    } else {
        print("  Selected Camera     : None currently eligible")
    }

    if let profile = KeychainStore.loadOwnerProfile() {
        print("  Owner Profile       : Enrolled (\(profile.templates.count) local vectors in 0600 storage)")
    } else {
        print("  Owner Profile       : Not enrolled yet — run `perceptor enroll` to enable Owner-Only (\"Detect Me\")")
    }

    if authStatus == 3 {
        print("\nReady! Perceptor will never ask for camera permission mid-reading.")
        return 0
    } else {
        print("\nCamera access is not granted. Enable Perceptor in System Settings → Privacy & Security → Camera.")
        return 1
    }
}

// MARK: - Doctor

private func runDoctor() -> Int32 {
    defer {
        HardwareProbe.resetAllSPUAccelGyro()
    }

    let power = PowerMonitor()
    let config = PerceptorConfig.load()
    let clamshell = HardwareProbe.readClamshellState()
    let runner = VisionRunner()

    print("Perceptor Hardware & System Doctor")
    print("==================================")

    // 1. System Info
    let chip = readSysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
    let model = readSysctlString("hw.model") ?? "Mac"
    let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    print("\n[System]")
    print("  Chip / Model        : \(chip) (\(model))")
    print("  macOS               : \(osVersion)")

    // 2. Clamshell & Lid
    print("\n[Clamshell & Lid]")
    let modeStr = clamshell.isClamshell ? "Clamshell (Lid Closed)" : "Laptop (Lid Open)"
    print("  Hardware Mode       : \(modeStr)")
    print("  AppleClamshellState : \(clamshell.isClamshell ? "1 (closed)" : "0 (open)")")
    print("  Built-in Display    : \(clamshell.builtInDisplayOnline ? "Online" : "Offline")")
    if let lidAngle = clamshell.lidAngleDegrees {
        print(String(format: "  Lid Angle (MagAlpha): %.1f°", lidAngle))
    } else {
        print("  Lid Angle (MagAlpha): unavailable")
    }
    if let lux = clamshell.currentLux {
        print("  Ambient Light (ALS) : \(lux) lux")
    } else {
        print("  Ambient Light (ALS) : unavailable")
    }

    // 3. Displays
    print("\n[Online Displays]")
    let displays = enumerateOnlineDisplays()
    if displays.isEmpty {
        print("  (none detected)")
    } else {
        for display in displays {
            let kind = display.isBuiltIn ? "Built-in" : "External"
            let sleepState = display.isAsleep ? "asleep" : "awake"
            let nameSuffix = display.name.map { " — \($0)" } ?? ""
            print("  Display \(display.id): \(kind)\(nameSuffix) (\(display.width)x\(display.height), \(sleepState))")
        }
    }

    // 4. Power & Idle Timing
    let powerSource = power.currentPowerSource()
    let displaySleepSec = power.displaySleepTimeoutSeconds()
    let hidIdleSec = power.hidIdleSeconds()
    let locked = power.isScreenLockedOrOffConsole()
    let allAsleep = power.isAllDisplaysAsleep()
    let extAssertion = power.hasExternalDisplaySleepAssertion()
    let audioRunning = power.isAudioOutputRunning()
    print("\n[Power & Idle Timing]")
    print("  Power Source        : \(powerSource)")
    if displaySleepSec <= 0 {
        print("  Display Sleep Timer : Never (Perceptor dormant — no checks scheduled)")
        print("  Perceptor Trigger   : Dormant (auto-resumes if Display Sleep changes)")
    } else {
        let lead = min(config.leadTimeSeconds, max(5.0, displaySleepSec * 0.25))
        let triggerAt = max(10.0, displaySleepSec - lead)
        print(String(format: "  Display Sleep Timer : %.0fs (%.1f min)", displaySleepSec, displaySleepSec / 60.0))
        print(String(format: "  Perceptor Trigger   : %.0fs idle (lead %.0fs before dim)", triggerAt, lead))
    }
    print(String(format: "  Current HIDIdleTime : %.2fs", hidIdleSec))
    print("  Screen Locked/Off   : \(locked ? "Yes" : "No")")
    print("  All Displays Asleep : \(allAsleep ? "Yes" : "No")")
    print("  External Assertion  : \(extAssertion ? "Active (PreventUserIdleDisplaySleep)" : "None")")
    print("  Audio Output Active : \(audioRunning ? "Yes" : "No")")

    // 5. Tier-1 Non-Camera Sensors (SPU + Multitouch)
    print("\n[Tier-1 Sensors (Non-Camera)]")
    if clamshell.isClamshell {
        print("  Trackpad Multitouch : Inactive (clamshell)")
    } else {
        let touchActive = HardwareProbe.checkMultitouchRestingContact(durationSeconds: 0.15)
        print("  Trackpad Multitouch : \(touchActive ? "Contact detected" : "Healthy (no current touch)")")
    }

    let spu = HardwareProbe.sampleSPUAccelerometerRMS(durationSeconds: 0.5)
    HardwareProbe.resetAllSPUAccelGyro()
    if spu.sampleCount > 0 {
        print(String(format: "  SPU Accel (0.5s)    : Healthy (%d samples, %.5f g RMS; ReportInterval=0 teardown verified)", spu.sampleCount, spu.rmsG))
    } else {
        print("  SPU Accel (0.5s)    : 0 samples returned (ReportInterval=0 reset executed)")
    }

    // 6. Physical Cameras via VisionRunner
    print("\n[Physical Cameras (via perceptor-vision)]")
    if let camResp = runner.queryCameras() {
        print("  Camera TCC Auth     : \(formatAuthStatus(camResp.authorizationStatus))")
        print("  Continuity Camera   : Excluded (transport 'othr', iPhone/iPad & Desk View blocked)")
        if let selected = camResp.selectedCamera {
            let usage = selected.isInUse ? "in use" : "available"
            print("  Selected Camera     : \(selected.name) [transport='\(selected.transport)', \(selected.isBuiltIn ? "built-in" : "wired external"), \(usage)]")
        } else {
            print("  Selected Camera     : None eligible (\(camResp.clamshell ? "clamshell without wired camera" : "no eligible physical camera"))")
        }
        if !camResp.allPhysicalCameras.isEmpty {
            print("  All Physical Cams   :")
            for cam in camResp.allPhysicalCameras {
                let marker = (cam.id == camResp.selectedCamera?.id) ? "*" : " "
                var flags: [String] = ["transport='\(cam.transport)'"]
                flags.append(cam.isBuiltIn ? "built-in" : "external")
                if cam.isSuspended { flags.append("suspended") }
                if cam.isInUse { flags.append("in-use") }
                print("    \(marker) \(cam.name) (\(flags.joined(separator: ", ")))")
            }
        }
    } else {
        print("  ERROR: Could not query perceptor-vision helper. Ensure binaries are built (make app).")
    }

    // 7. Owner Enrollment & Daemon Status
    print("\n[Owner Enrollment & Service]")
    if let profile = KeychainStore.loadOwnerProfile() {
        let formattedDate = ISO8601DateFormatter().string(from: profile.enrolledAt)
        print("  Owner Profile       : Enrolled (\(profile.templates.count) local vectors, \(formattedDate))")
    } else {
        print("  Owner Profile       : Not enrolled (run `perceptor enroll` for Owner-Only mode)")
    }
    print("  Owner-Only Mode     : \(config.ownerOnly ? "ON (default)" : "OFF")")
    print("  Camera Fallback     : \(config.cameraFallbackEnabled ? "ON (Smart Cascade)" : "OFF (Sensors Only)")")
    print("  LaunchAgent         : \(FileManager.default.fileExists(atPath: launchAgentPlistURL.path) ? "Installed (\(launchAgentPlistURL.path))" : "Not installed")")
    print("  Perceptor.app       : \(isPerceptorAppRunning() ? "Running" : "Not running")")

    return 0
}

// MARK: - Check

private func runCheck(json: Bool) -> Int32 {
    defer {
        HardwareProbe.resetAllSPUAccelGyro()
    }

    let engine = PerceptorEngine(config: .load(), powerMonitor: PowerMonitor(), visionRunner: VisionRunner())
    let status = engine.runImmediateCheck()

    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(status), let text = String(data: data, encoding: .utf8) {
            print(text)
            return 0
        }
        fputs("Failed to encode status as JSON\n", stderr)
        return 1
    }

    print("Perceptor Immediate Check")
    print("-------------------------")
    print("  State          : \(status.state.rawValue)")
    print("  Mode           : \(status.mode.rawValue)")
    print("  Signal         : \(status.lastSignal.rawValue)")
    if !status.lastCheckDetail.isEmpty {
        print("  Detail         : \(status.lastCheckDetail)")
    }
    if let cam = status.activeCameraName {
        print("  Camera         : \(cam)")
    }
    if status.displaySleepSeconds <= 0 {
        print(String(format: "  HID Idle       : %.1fs / Never (%@)", status.hidIdleSeconds, status.powerSource))
    } else {
        print(String(format: "  HID Idle       : %.1fs / %.0fs (%@)", status.hidIdleSeconds, status.displaySleepSeconds, status.powerSource))
    }
    print("  Owner-Only     : \(status.ownerOnlyEnabled ? "ON" : "OFF") (enrolled: \(status.ownerEnrolled ? "yes" : "no"))")
    return 0
}

// MARK: - Enroll / Unenroll

private func runEnroll(args: [String]) -> Int32 {
    var samples = 5
    var i = 0
    while i < args.count {
        if args[i] == "--samples", i + 1 < args.count, let n = Int(args[i + 1]), n >= 1, n <= 20 {
            samples = n
            i += 2
        } else {
            fputs("Invalid option: \(args[i])\n", stderr)
            return 1
        }
    }

    print("Enrolling your face locally (\(samples) samples, ~\(Int(Double(samples) * 0.7))s)...")
    print("Look naturally at your screen. Zero photos are saved; only anonymous feature vectors are stored locally (0600 file, zero network, zero iCloud).")
    fflush(stdout)

    let runner = VisionRunner()
    let resp = runner.runEnroll(samples: samples)
    if resp.success {
        let cam = resp.cameraName ?? "physical camera"
        print("Success: Enrolled \(resp.sampleCount) feature vectors using \(cam).")
        return 0
    } else {
        fputs("Enrollment failed: \(resp.error ?? "unknown error")\n", stderr)
        return 1
    }
}

private func runUnenroll() -> Int32 {
    do {
        try KeychainStore.deleteOwnerProfile()
        print("Deleted enrolled owner face vectors from local storage.")
        return 0
    } catch {
        fputs("Failed to delete owner profile: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

// MARK: - Status

private func runStatus() -> Int32 {
    let config = PerceptorConfig.load()
    let enrolled = KeychainStore.loadOwnerProfile()
    let agentInstalled = FileManager.default.fileExists(atPath: launchAgentPlistURL.path)
    let appRunning = isPerceptorAppRunning()

    print("Perceptor Status")
    print("----------------")
    print("  Perceptor.app       : \(appRunning ? "Running" : "Stopped")")
    print("  LaunchAgent         : \(agentInstalled ? "Installed" : "Not installed") (\(launchAgentPlistURL.path))")
    print("  Config Path         : \(PerceptorConfig.defaultConfigURL.path)")
    print("  Monitoring          : \(config.paused ? "Paused" : "Active")")
    print("  Manual Keep Awake   : \(config.manualKeepAwake ? "ON" : "OFF")")
    print("  Owner-Only          : \(config.ownerOnly ? "ON" : "OFF")")
    if let profile = enrolled {
        print("  Owner Enrolled      : Yes (\(profile.templates.count) vectors)")
    } else {
        print("  Owner Enrolled      : No")
    }
    print("  Camera Fallback     : \(config.cameraFallbackEnabled ? "ON (Smart Cascade)" : "OFF (Sensors Only)")")
    print("  Audio Guard         : \(config.keepAwakeWhileAudioPlaying ? "ON" : "OFF")")
    return 0
}

// MARK: - Config

private func runConfig(args: [String]) -> Int32 {
    var config = PerceptorConfig.load()
    var modified = false

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--owner-only":
            guard i + 1 < args.count, let val = parseBoolFlag(args[i + 1]) else {
                fputs("Expected on|off after --owner-only\n", stderr)
                return 1
            }
            config.ownerOnly = val
            modified = true
            i += 2
        case "--camera":
            guard i + 1 < args.count, let val = parseBoolFlag(args[i + 1]) else {
                fputs("Expected on|off after --camera\n", stderr)
                return 1
            }
            config.cameraFallbackEnabled = val
            modified = true
            i += 2
        case "--audio-guard":
            guard i + 1 < args.count, let val = parseBoolFlag(args[i + 1]) else {
                fputs("Expected on|off after --audio-guard\n", stderr)
                return 1
            }
            config.keepAwakeWhileAudioPlaying = val
            modified = true
            i += 2
        case "--manual-awake":
            guard i + 1 < args.count, let val = parseBoolFlag(args[i + 1]) else {
                fputs("Expected on|off after --manual-awake\n", stderr)
                return 1
            }
            config.manualKeepAwake = val
            modified = true
            i += 2
        case "--pause":
            config.paused = true
            modified = true
            i += 1
        case "--resume":
            config.paused = false
            modified = true
            i += 1
        default:
            fputs("Unknown config option: \(arg)\n", stderr)
            return 1
        }
    }

    if modified {
        do {
            try config.save()
            print("Saved configuration to \(PerceptorConfig.defaultConfigURL.path)")
        } catch {
            fputs("Failed to save config: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(config), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    return 0
}

private func parseBoolFlag(_ value: String) -> Bool? {
    switch value.lowercased() {
    case "on", "true", "1", "yes": return true
    case "off", "false", "0", "no": return false
    default: return nil
    }
}

// MARK: - LaunchAgent Install / Uninstall

private func resolvedCurrentExecutableURL() -> URL {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    if size > 0 {
        var buffer = [CChar](repeating: 0, count: Int(size))
        if _NSGetExecutablePath(&buffer, &size) == 0 {
            return URL(fileURLWithPath: String(cString: buffer))
                .standardizedFileURL
                .resolvingSymlinksInPath()
        }
    }
    return URL(fileURLWithPath: CommandLine.arguments[0])
        .standardizedFileURL
        .resolvingSymlinksInPath()
}

private func resolvePerceptorAppExecutable() -> String? {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let selfPath = resolvedCurrentExecutableURL()
    let siblingAppExec = selfPath.deletingLastPathComponent().appendingPathComponent("Perceptor").path
    let bundleMacOSAppExec = selfPath.deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("MacOS/Perceptor").path

    let candidates = [
        "/Applications/Perceptor.app/Contents/MacOS/Perceptor",
        "\(home)/Applications/Perceptor.app/Contents/MacOS/Perceptor",
        bundleMacOSAppExec,
        siblingAppExec,
        "\(fm.currentDirectoryPath)/build/Perceptor.app/Contents/MacOS/Perceptor",
    ]
    for path in candidates where fm.isExecutableFile(atPath: path) {
        return path
    }
    return nil
}

private func runInstall() -> Int32 {
    guard let execPath = resolvePerceptorAppExecutable() else {
        fputs("Could not find Perceptor.app executable. Build/install first with `make install` or `make app`.\n", stderr)
        return 1
    }

    let fm = FileManager.default
    let agentsDir = launchAgentPlistURL.deletingLastPathComponent()
    let logDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Perceptor", isDirectory: true)

    do {
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": launchAgentLabel,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": [
                "SuccessfulExit": false,
            ],
            "ProcessType": "Background",
            "StandardOutPath": logDir.appendingPathComponent("perceptor.out.log").path,
            "StandardErrorPath": logDir.appendingPathComponent("perceptor.err.log").path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: launchAgentPlistURL, options: .atomic)
    } catch {
        fputs("Failed to write LaunchAgent plist: \(error.localizedDescription)\n", stderr)
        return 1
    }

    let uid = getuid()
    _ = runSubprocess("/bin/launchctl", ["bootout", "gui/\(uid)/\(launchAgentLabel)"])
    var status = runSubprocess("/bin/launchctl", ["bootstrap", "gui/\(uid)", launchAgentPlistURL.path])
    if status != 0 {
        status = runSubprocess("/bin/launchctl", ["load", "-w", launchAgentPlistURL.path])
    }

    if status == 0 {
        print("Installed & started LaunchAgent: \(launchAgentPlistURL.path)")
        print("Executable: \(execPath)")
        return 0
    } else {
        fputs("Wrote \(launchAgentPlistURL.path), but launchctl failed (exit \(status)).\n", stderr)
        return 1
    }
}

private func runUninstall() -> Int32 {
    let uid = getuid()
    let status = runSubprocess("/bin/launchctl", ["bootout", "gui/\(uid)/\(launchAgentLabel)"])
    if status != 0, FileManager.default.fileExists(atPath: launchAgentPlistURL.path) {
        _ = runSubprocess("/bin/launchctl", ["unload", "-w", launchAgentPlistURL.path])
    }

    if FileManager.default.fileExists(atPath: launchAgentPlistURL.path) {
        do {
            try FileManager.default.removeItem(at: launchAgentPlistURL)
            print("Uninstalled LaunchAgent: \(launchAgentPlistURL.path)")
        } catch {
            fputs("Failed to remove LaunchAgent plist: \(error.localizedDescription)\n", stderr)
            return 1
        }
    } else {
        print("LaunchAgent was not installed.")
    }
    return 0
}

// MARK: - System & Display Helpers

private struct OnlineDisplayInfo {
    let id: CGDirectDisplayID
    let width: Int
    let height: Int
    let isBuiltIn: Bool
    let isAsleep: Bool
    let name: String?
}

private func enumerateOnlineDisplays() -> [OnlineDisplayInfo] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
        return []
    }
    var ids = Array(repeating: CGDirectDisplayID(0), count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
        return []
    }
    let ioNames = readIORegistryDisplayProductNames()
    return ids.prefix(Int(count)).map { displayID in
        let isBuiltIn = CGDisplayIsBuiltin(displayID) != 0
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID)
        let matchedName = isBuiltIn
            ? "Built-in Liquid Retina Display"
            : (ioNames["\(vendor):\(model)"] ?? ioNames.values.first)
        return OnlineDisplayInfo(
            id: displayID,
            width: CGDisplayPixelsWide(displayID),
            height: CGDisplayPixelsHigh(displayID),
            isBuiltIn: isBuiltIn,
            isAsleep: CGDisplayIsAsleep(displayID) != 0,
            name: matchedName
        )
    }
}

private func readIORegistryDisplayProductNames() -> [String: String] {
    var result: [String: String] = [:]
    for className in ["IOMobileFramebufferShim", "AppleCLCD2"] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            continue
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let attrsRef = IORegistryEntryCreateCFProperty(service, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let attrs = attrsRef as? [String: Any],
                  let productAttrs = attrs["ProductAttributes"] as? [String: Any],
                  let productName = productAttrs["ProductName"] as? String else {
                continue
            }
            let vendor = (productAttrs["LegacyManufacturerID"] as? NSNumber)?.uint32Value ?? 0
            let productID = (productAttrs["ProductID"] as? NSNumber)?.uint32Value ?? 0
            result["\(vendor):\(productID)"] = productName
        }
        if !result.isEmpty {
            break
        }
    }
    return result
}

private func readSysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

private func formatAuthStatus(_ raw: Int) -> String {
    switch raw {
    case 0: return "Not Determined (will prompt on first use)"
    case 1: return "Restricted"
    case 2: return "Denied (grant in System Settings → Privacy & Security → Camera)"
    case 3: return "Authorized"
    default: return "Unknown (\(raw))"
    }
}

private func isPerceptorAppRunning() -> Bool {
    let status = runSubprocess("/usr/bin/pgrep", ["-f", "Perceptor\\.app/Contents/MacOS/Perceptor"])
    return status == 0
}

@discardableResult
private func runSubprocess(_ path: String, _ arguments: [String]) -> Int32 {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: path)
    proc.arguments = arguments
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    } catch {
        return -1
    }
}

exit(main())
