import AppKit
import Foundation
import PerceptorCore

final class StatusBarController: NSObject, NSMenuDelegate {
    private let engine: PerceptorEngine
    private let visionRunner: VisionRunner
    private let statusItem: NSStatusItem
    private let menu: NSMenu

    private let statusLineItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let detailLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let grantCameraAccessItem = NSMenuItem(title: "Grant Camera Access…", action: #selector(grantCameraAccess), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "Pause Monitoring", action: #selector(togglePause), keyEquivalent: "")
    private let manualKeepAwakeItem = NSMenuItem(title: "Keep Awake Now (Manual)", action: #selector(toggleManualKeepAwake), keyEquivalent: "")
    private let runCheckNowItem = NSMenuItem(title: "Run Check Now", action: #selector(runCheckNow), keyEquivalent: "")
    private let ownerOnlyItem = NSMenuItem(title: "Owner-Only (\"Detect Me\")", action: #selector(toggleOwnerOnly), keyEquivalent: "")
    private let enrollItem = NSMenuItem(title: "Enroll My Face…", action: #selector(enrollFace), keyEquivalent: "")
    private let clearEnrollmentItem = NSMenuItem(title: "Clear Enrolled Face", action: #selector(clearEnrollment), keyEquivalent: "")
    private let cameraFallbackItem = NSMenuItem(title: "Camera Fallback (Smart Cascade)", action: #selector(toggleCameraFallback), keyEquivalent: "")
    private let audioGuardItem = NSMenuItem(title: "Keep Awake While Audio Playing", action: #selector(toggleAudioGuard), keyEquivalent: "")
    private let startAtLoginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "Quit Perceptor", action: #selector(quitApp), keyEquivalent: "q")

    private var isCheckingNow = false
    private var isEnrolling = false
    private var isRequestingPermission = false
    private var cameraAuthStatus: Int?
    private let workQueue = DispatchQueue(label: "com.shreyash.perceptor.ui-actions", qos: .userInitiated)

    init(engine: PerceptorEngine, visionRunner: VisionRunner) {
        self.engine = engine
        self.visionRunner = visionRunner
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.menu = NSMenu()
        super.init()

        setupMenu()
        statusItem.menu = menu

        engine.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                self?.render(status: status)
            }
        }

        render(status: engine.currentStatus())
    }

    func refresh() {
        let status = engine.currentStatus()
        if Thread.isMainThread {
            render(status: status)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.render(status: status)
            }
        }
    }

    func updateCameraAuthStatus(_ status: Int?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cameraAuthStatus = status
            self.render(status: self.engine.currentStatus())
        }
    }

    func refreshCameraAuthStatusAsync() {
        workQueue.async { [weak self] in
            guard let self else { return }
            if let cams = self.visionRunner.queryCameras() {
                self.updateCameraAuthStatus(cams.authorizationStatus)
            }
        }
    }

    private func setupMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        statusLineItem.isEnabled = false
        detailLineItem.isEnabled = false
        grantCameraAccessItem.isHidden = true

        for item in [
            grantCameraAccessItem,
            pauseItem,
            manualKeepAwakeItem,
            runCheckNowItem,
            ownerOnlyItem,
            enrollItem,
            clearEnrollmentItem,
            cameraFallbackItem,
            audioGuardItem,
            startAtLoginItem,
            quitItem,
        ] {
            item.target = self
        }

        menu.addItem(statusLineItem)
        menu.addItem(detailLineItem)
        menu.addItem(grantCameraAccessItem)
        menu.addItem(.separator())
        menu.addItem(pauseItem)
        menu.addItem(manualKeepAwakeItem)
        menu.addItem(runCheckNowItem)
        menu.addItem(.separator())
        menu.addItem(ownerOnlyItem)
        menu.addItem(enrollItem)
        menu.addItem(clearEnrollmentItem)
        menu.addItem(cameraFallbackItem)
        menu.addItem(audioGuardItem)
        menu.addItem(.separator())
        menu.addItem(startAtLoginItem)
        menu.addItem(quitItem)
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        render(status: engine.refreshStatusSnapshot())
        refreshCameraAuthStatusAsync()
    }

    // MARK: - Rendering

    private func render(status: EngineStatus) {
        updateStatusIcon(for: status.state)

        statusLineItem.title = formatStatusHeadline(status)
        detailLineItem.title = formatDetailLine(status)

        let needsCameraAuth: Bool
        if let auth = cameraAuthStatus {
            needsCameraAuth = (auth != 3) && (status.cameraFallbackEnabled || status.state == .needsPermission)
        } else {
            needsCameraAuth = (status.state == .needsPermission)
        }
        grantCameraAccessItem.isHidden = !needsCameraAuth
        grantCameraAccessItem.title = isRequestingPermission ? "Requesting Camera Access…" : "Grant Camera Access…"
        grantCameraAccessItem.isEnabled = !isRequestingPermission

        pauseItem.title = status.paused ? "Resume Monitoring" : "Pause Monitoring"
        manualKeepAwakeItem.state = status.manualKeepAwake ? .on : .off

        runCheckNowItem.title = isCheckingNow ? "Running Check…" : "Run Check Now"
        runCheckNowItem.isEnabled = !isCheckingNow && !isEnrolling

        ownerOnlyItem.state = status.ownerOnlyEnabled ? .on : .off

        enrollItem.title = isEnrolling ? "Enrolling Face…" : "Enroll My Face…"
        enrollItem.isEnabled = !isEnrolling && !isCheckingNow

        let enrolled = status.ownerEnrolled || KeychainStore.hasOwnerProfile()
        clearEnrollmentItem.isEnabled = enrolled && !isEnrolling

        cameraFallbackItem.state = status.cameraFallbackEnabled ? .on : .off
        audioGuardItem.state = engine.config.keepAwakeWhileAudioPlaying ? .on : .off
        startAtLoginItem.state = LaunchAgentManager.isInstalled ? .on : .off
    }

    private func updateStatusIcon(for state: EngineState) {
        let symbolName: String
        let accessibilityLabel: String
        switch state {
        case .monitoring:
            symbolName = "eye"
            accessibilityLabel = "Perceptor: Monitoring"
        case .holdingAwake:
            symbolName = "eye.fill"
            accessibilityLabel = "Perceptor: Keeping Display Awake"
        case .paused:
            symbolName = "eye.slash"
            accessibilityLabel = "Perceptor: Paused"
        case .dormantNeverSleep:
            symbolName = "moon.zzz"
            accessibilityLabel = "Perceptor: Dormant (Display Sleep is Never)"
        case .noCameraClamshell:
            symbolName = "eye.trianglebadge.exclamationmark"
            accessibilityLabel = "Perceptor: No Camera in Clamshell"
        case .needsPermission:
            symbolName = "eye.trianglebadge.exclamationmark"
            accessibilityLabel = "Perceptor: Camera Permission Needed"
        case .needsEnrollment:
            symbolName = "eye.trianglebadge.exclamationmark"
            accessibilityLabel = "Perceptor: Face Enrollment Needed"
        }

        guard let button = statusItem.button else { return }
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel) {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.title = "P"
        }
        button.toolTip = accessibilityLabel
    }

    private func formatStatusHeadline(_ status: EngineStatus) -> String {
        let modeLabel = status.mode == .clamshell ? "Clamshell" : "Laptop"
        switch status.state {
        case .monitoring:
            if let cam = status.activeCameraName, !cam.isEmpty {
                return "Active • \(modeLabel) • \(cam)"
            }
            if !status.cameraFallbackEnabled {
                return "Active • \(modeLabel) • Sensors Only"
            }
            return "Active • \(modeLabel)"
        case .holdingAwake:
            if status.manualKeepAwake {
                return "Keeping Awake • Manual Override"
            }
            if let cam = status.activeCameraName, !cam.isEmpty {
                return "Keeping Awake • \(modeLabel) • \(cam)"
            }
            return "Keeping Awake • \(modeLabel)"
        case .paused:
            return "Paused • \(modeLabel)"
        case .dormantNeverSleep:
            return "Dormant • Display Sleep is Never"
        case .noCameraClamshell:
            return "Paused — No camera in clamshell"
        case .needsPermission:
            return "Action Needed — Grant Camera Access"
        case .needsEnrollment:
            return "Action Needed — Enroll Your Face"
        }
    }

    private func formatDetailLine(_ status: EngineStatus) -> String {
        if status.state == .dormantNeverSleep {
            return "No checks scheduled • \(status.powerSource)"
        }
        var parts: [String] = []
        if status.lastCheckAt != nil || !status.lastCheckDetail.isEmpty {
            let signalTitle = humanSignalName(status.lastSignal)
            if status.lastCheckDetail.isEmpty {
                parts.append("Last: \(signalTitle)")
            } else {
                parts.append("Last: \(signalTitle) (\(status.lastCheckDetail))")
            }
        } else {
            let idle = formatDuration(status.hidIdleSeconds)
            let sleep = status.displaySleepSeconds > 0 ? formatDuration(status.displaySleepSeconds) : "Never"
            parts.append("Idle \(idle) / \(sleep) • \(status.powerSource)")
        }

        if let next = status.nextCheckInSeconds, next > 0, !status.paused {
            parts.append("Next in \(formatDuration(next))")
        }
        return parts.joined(separator: " • ")
    }

    private func humanSignalName(_ signal: CheckSignal) -> String {
        switch signal {
        case .trackpad: return "Trackpad"
        case .imu: return "IMU Motion"
        case .vision: return "Vision"
        case .audio: return "Audio Playing"
        case .manualOverride: return "Manual"
        case .idle: return "Idle"
        case .externalAssertion: return "App Keeping Awake"
        case .locked: return "Screen Locked"
        case .displayAsleep: return "Display Asleep"
        case .noCameraClamshell: return "No Camera"
        case .cameraPermissionDenied: return "No Permission"
        case .ownerNotEnrolled: return "Not Enrolled"
        case .cameraInUse: return "Camera In Use"
        case .paused: return "Paused"
        case .neverSleep: return "Display Sleep Never"
        case .error: return "Error"
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return "\(mins)m \(secs)s"
        }
        return "\(secs)s"
    }

    // MARK: - Actions

    @objc private func togglePause() {
        engine.updateConfig { cfg in
            cfg.paused.toggle()
        }
        refresh()
    }

    @objc private func toggleManualKeepAwake() {
        engine.updateConfig { cfg in
            cfg.manualKeepAwake.toggle()
        }
        refresh()
    }

    @objc private func runCheckNow() {
        guard !isCheckingNow && !isEnrolling else { return }
        isCheckingNow = true
        render(status: engine.currentStatus())

        workQueue.async { [weak self] in
            guard let self else { return }
            let updated = self.engine.runImmediateCheck()
            DispatchQueue.main.async {
                self.isCheckingNow = false
                self.render(status: updated)
            }
        }
    }

    @objc private func toggleOwnerOnly() {
        engine.updateConfig { cfg in
            cfg.ownerOnly.toggle()
        }
        refresh()
    }

    @objc private func enrollFace() {
        guard !isEnrolling && !isCheckingNow else { return }

        NSApp.activate(ignoringOtherApps: true)
        let prompt = NSAlert()
        prompt.alertStyle = .informational
        prompt.messageText = "Enroll Your Face (100% Local)"
        prompt.informativeText = "Look naturally at your screen for 3 seconds — zero photos are saved.\n\nPerceptor extracts 5 anonymous Vision feature vectors in RAM and stores them strictly locally in ~/Library/Application Support/Perceptor/owner-profile.json (0600 permissions, zero network, zero iCloud)."
        prompt.addButton(withTitle: "Start Enrollment")
        prompt.addButton(withTitle: "Cancel")

        guard prompt.runModal() == .alertFirstButtonReturn else { return }

        isEnrolling = true
        render(status: engine.currentStatus())

        workQueue.async { [weak self] in
            guard let self else { return }
            let response = self.visionRunner.runEnroll(samples: 5)
            self.engine.handleTopologyChange()
            let updated = self.engine.currentStatus()

            DispatchQueue.main.async {
                self.isEnrolling = false
                self.render(status: updated)

                NSApp.activate(ignoringOtherApps: true)
                let resultAlert = NSAlert()
                if response.success {
                    resultAlert.alertStyle = .informational
                    resultAlert.messageText = "Face Enrolled Successfully"
                    let cam = response.cameraName ?? "selected camera"
                    resultAlert.informativeText = "Captured \(response.sampleCount) local feature vectors using \(cam). Zero images were written to disk.\n\nOwner-Only (\"Detect Me\") is ready."
                } else {
                    resultAlert.alertStyle = .warning
                    resultAlert.messageText = "Enrollment Failed"
                    resultAlert.informativeText = response.error ?? "Could not detect a clear face looking at the screen. Ensure your camera has permission and try again."
                }
                resultAlert.addButton(withTitle: "OK")
                resultAlert.runModal()
            }
        }
    }

    @objc private func clearEnrollment() {
        do {
            try KeychainStore.deleteOwnerProfile()
            engine.handleTopologyChange()
            refresh()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could Not Clear Enrolled Face"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    @objc private func grantCameraAccess() {
        guard !isRequestingPermission else { return }
        isRequestingPermission = true
        render(status: engine.currentStatus())

        workQueue.async { [weak self] in
            guard let self else { return }
            let currentAuth = self.visionRunner.queryCameras()?.authorizationStatus ?? self.cameraAuthStatus ?? 0
            if currentAuth == 0 {
                let perm = self.visionRunner.requestCameraPermission(timeoutSeconds: 60.0)
                self.engine.handleTopologyChange()
                let updated = self.engine.currentStatus()
                DispatchQueue.main.async {
                    self.isRequestingPermission = false
                    self.cameraAuthStatus = perm?.status
                    self.render(status: updated)
                }
            } else if currentAuth == 1 || currentAuth == 2 {
                DispatchQueue.main.async {
                    self.isRequestingPermission = false
                    self.cameraAuthStatus = currentAuth
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                        NSWorkspace.shared.open(url)
                    }
                    self.render(status: self.engine.currentStatus())
                }
            } else {
                self.engine.handleTopologyChange()
                let updated = self.engine.currentStatus()
                DispatchQueue.main.async {
                    self.isRequestingPermission = false
                    self.cameraAuthStatus = currentAuth
                    self.render(status: updated)
                }
            }
        }
    }

    @objc private func toggleCameraFallback() {
        var turnedOn = false
        engine.updateConfig { cfg in
            cfg.cameraFallbackEnabled.toggle()
            turnedOn = cfg.cameraFallbackEnabled
        }
        refresh()

        if turnedOn {
            workQueue.async { [weak self] in
                guard let self else { return }
                guard let cams = self.visionRunner.queryCameras() else { return }
                if cams.authorizationStatus == 0 {
                    let perm = self.visionRunner.requestCameraPermission(timeoutSeconds: 60.0)
                    self.engine.handleTopologyChange()
                    self.updateCameraAuthStatus(perm?.status)
                } else {
                    self.updateCameraAuthStatus(cams.authorizationStatus)
                }
            }
        }
    }

    @objc private func toggleAudioGuard() {
        engine.updateConfig { cfg in
            cfg.keepAwakeWhileAudioPlaying.toggle()
        }
        refresh()
    }

    @objc private func toggleStartAtLogin() {
        do {
            if LaunchAgentManager.isInstalled {
                try LaunchAgentManager.uninstall()
            } else {
                try LaunchAgentManager.installAndLoad()
            }
            refresh()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "LaunchAgent Update Failed"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
