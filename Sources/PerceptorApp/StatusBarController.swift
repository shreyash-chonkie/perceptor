import AppKit
import Foundation
import PerceptorCore

final class StatusBarController: NSObject, NSMenuDelegate {
    private static let suppressKeepAwakeAlertKey = "com.shreyash.perceptor.suppressKeepAwakeAlert"

    private let engine: PerceptorEngine
    private let visionRunner: VisionRunner
    private let updateManager: UpdateManager
    private let statusItem: NSStatusItem
    private let menu: NSMenu

    // Header items
    private let statusLineItem = NSMenuItem(title: "Perceptor is Running", action: nil, keyEquivalent: "")
    private let lastCheckLineItem = NSMenuItem(title: "Last check: None", action: nil, keyEquivalent: "")
    private let nextCheckLineItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let grantCameraAccessItem = NSMenuItem(title: "Grant Camera Access…", action: #selector(grantCameraAccess), keyEquivalent: "")

    // Primary actions
    private let pauseItem = NSMenuItem(title: "Pause Perceptor", action: #selector(togglePause), keyEquivalent: "")
    private let keepAwakeMenuItem = NSMenuItem(title: "Keep Awake", action: nil, keyEquivalent: "")
    private let keepAwakeSubmenu = NSMenu(title: "Keep Awake")
    private let keepAwakeManualItem = NSMenuItem(title: "Keep Awake", action: #selector(toggleManualKeepAwake), keyEquivalent: "")
    private let keepAwakeAudioItem = NSMenuItem(title: "While Audio is Playing", action: #selector(toggleAudioGuard), keyEquivalent: "")
    private let runNowItem = NSMenuItem(title: "Run Perceptor Now", action: #selector(runCheckNow), keyEquivalent: "")

    // Detection options
    private let ownerOnlyMenuItem = NSMenuItem(title: "Owner Only", action: nil, keyEquivalent: "")
    private let ownerOnlySubmenu = NSMenu(title: "Owner Only")
    private let ownerOnlyToggleItem = NSMenuItem(title: "Enable Owner Only", action: #selector(toggleOwnerOnly), keyEquivalent: "")
    private let enrollItem = NSMenuItem(title: "Enroll Face…", action: #selector(enrollFace), keyEquivalent: "")
    private let clearEnrollmentItem = NSMenuItem(title: "Clear Enrolled Face", action: #selector(clearEnrollment), keyEquivalent: "")
    private let cameraFallbackItem = NSMenuItem(title: "Camera Fallback", action: #selector(toggleCameraFallback), keyEquivalent: "")

    // Preferences submenu & Quit
    private let preferencesMenuItem = NSMenuItem(title: "Preferences", action: nil, keyEquivalent: "")
    private let preferencesSubmenu = NSMenu(title: "Preferences")
    private let startAtLoginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
    private let autoUpdatesItem = NSMenuItem(title: "Enable Automatic Updates", action: #selector(toggleAutoUpdates), keyEquivalent: "")
    private let checkForUpdatesItem = NSMenuItem(title: "Check for Updates", action: #selector(checkForUpdates), keyEquivalent: "")
    private let uninstallItem = NSMenuItem(title: "Uninstall Perceptor", action: #selector(uninstallApp), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "Quit Perceptor", action: #selector(quitApp), keyEquivalent: "")

    private static let nextCheckTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private var isCheckingNow = false
    private var isEnrolling = false
    private var isRequestingPermission = false
    private var isCheckingForUpdates = false
    private var cameraAuthStatus: Int?
    private let workQueue = DispatchQueue(label: "com.shreyash.perceptor.ui-actions", qos: .userInitiated)

    init(engine: PerceptorEngine, visionRunner: VisionRunner, updateManager: UpdateManager) {
        self.engine = engine
        self.visionRunner = visionRunner
        self.updateManager = updateManager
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
        keepAwakeSubmenu.autoenablesItems = false
        ownerOnlySubmenu.autoenablesItems = false
        preferencesSubmenu.autoenablesItems = false

        statusLineItem.isEnabled = false
        lastCheckLineItem.isEnabled = false
        nextCheckLineItem.isEnabled = false
        grantCameraAccessItem.isHidden = true

        for item in [
            grantCameraAccessItem,
            pauseItem,
            keepAwakeManualItem,
            keepAwakeAudioItem,
            runNowItem,
            ownerOnlyToggleItem,
            enrollItem,
            clearEnrollmentItem,
            cameraFallbackItem,
            startAtLoginItem,
            autoUpdatesItem,
            checkForUpdatesItem,
            uninstallItem,
            quitItem,
        ] {
            item.target = self
        }

        // Keep Awake submenu
        keepAwakeSubmenu.addItem(keepAwakeManualItem)
        keepAwakeSubmenu.addItem(keepAwakeAudioItem)
        keepAwakeMenuItem.submenu = keepAwakeSubmenu

        // Owner Only submenu
        ownerOnlySubmenu.addItem(ownerOnlyToggleItem)
        ownerOnlySubmenu.addItem(.separator())
        ownerOnlySubmenu.addItem(enrollItem)
        ownerOnlySubmenu.addItem(clearEnrollmentItem)
        ownerOnlyMenuItem.submenu = ownerOnlySubmenu

        // Preferences submenu (always a submenu)
        preferencesSubmenu.addItem(startAtLoginItem)
        preferencesSubmenu.addItem(autoUpdatesItem)
        preferencesSubmenu.addItem(checkForUpdatesItem)
        preferencesSubmenu.addItem(.separator())
        preferencesSubmenu.addItem(uninstallItem)
        preferencesMenuItem.submenu = preferencesSubmenu

        // Main menu
        menu.addItem(statusLineItem)
        menu.addItem(lastCheckLineItem)
        menu.addItem(nextCheckLineItem)
        menu.addItem(grantCameraAccessItem)
        menu.addItem(.separator())
        menu.addItem(pauseItem)
        menu.addItem(keepAwakeMenuItem)
        menu.addItem(runNowItem)
        menu.addItem(.separator())
        menu.addItem(ownerOnlyMenuItem)
        menu.addItem(cameraFallbackItem)
        menu.addItem(.separator())
        menu.addItem(preferencesMenuItem)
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

        // 1. Running / Inactive headline
        let isRunning = (status.state == .monitoring || status.state == .holdingAwake)
        statusLineItem.title = isRunning ? "Perceptor is Running" : "Perceptor is Inactive"

        // 2. Simple Last Check line (no parentheses)
        lastCheckLineItem.title = "Last check: \(simpleCheckResult(status))"

        // 3. Next check at <clock time>
        if let next = status.nextCheckInSeconds, next > 0, !status.paused, status.state != .dormantNeverSleep {
            let nextDate = Date().addingTimeInterval(next)
            let timeText = Self.nextCheckTimeFormatter.string(from: nextDate)
            nextCheckLineItem.title = "Next check at \(timeText)"
            nextCheckLineItem.isHidden = false
        } else {
            nextCheckLineItem.isHidden = true
        }

        // Camera access action (only shown when needed)
        let needsCameraAuth: Bool
        if let auth = cameraAuthStatus {
            needsCameraAuth = (auth != 3) && (status.cameraFallbackEnabled || status.state == .needsPermission)
        } else {
            needsCameraAuth = (status.state == .needsPermission)
        }
        grantCameraAccessItem.isHidden = !needsCameraAuth
        grantCameraAccessItem.title = isRequestingPermission ? "Requesting Camera Access…" : "Grant Camera Access…"
        grantCameraAccessItem.isEnabled = !isRequestingPermission

        // Pause / Resume
        pauseItem.title = status.paused ? "Resume Perceptor" : "Pause Perceptor"

        // Keep Awake submenu
        let audioGuardOn = engine.config.keepAwakeWhileAudioPlaying
        keepAwakeManualItem.state = status.manualKeepAwake ? .on : .off
        keepAwakeAudioItem.state = audioGuardOn ? .on : .off
        keepAwakeMenuItem.state = (status.manualKeepAwake || audioGuardOn) ? .on : .off

        // Run Perceptor Now
        runNowItem.title = isCheckingNow ? "Running…" : "Run Perceptor Now"
        runNowItem.isEnabled = !isCheckingNow && !isEnrolling

        // Owner Only: single direct "Enable Owner Only" item when unenrolled; submenu when enrolled
        let enrolled = status.ownerEnrolled || KeychainStore.hasOwnerProfile()
        if enrolled {
            ownerOnlyMenuItem.title = "Owner Only"
            ownerOnlyMenuItem.submenu = ownerOnlySubmenu
            ownerOnlyMenuItem.action = nil
            ownerOnlyMenuItem.target = nil
            ownerOnlyMenuItem.isEnabled = true
            ownerOnlyMenuItem.state = status.ownerOnlyEnabled ? .on : .off

            ownerOnlyToggleItem.state = status.ownerOnlyEnabled ? .on : .off
            ownerOnlyToggleItem.isEnabled = !isEnrolling
            enrollItem.title = isEnrolling ? "Enrolling Face…" : "Re-enroll Face…"
            enrollItem.isEnabled = !isEnrolling && !isCheckingNow
            clearEnrollmentItem.isHidden = false
            clearEnrollmentItem.isEnabled = !isEnrolling
        } else {
            ownerOnlyMenuItem.title = isEnrolling ? "Enrolling Face…" : "Enable Owner Only"
            ownerOnlyMenuItem.submenu = nil
            ownerOnlyMenuItem.target = self
            ownerOnlyMenuItem.action = #selector(enrollFace)
            ownerOnlyMenuItem.isEnabled = !isEnrolling && !isCheckingNow
            ownerOnlyMenuItem.state = .off
        }

        // Camera Fallback
        cameraFallbackItem.state = status.cameraFallbackEnabled ? .on : .off

        // Preferences submenu items
        startAtLoginItem.state = .off
        startAtLoginItem.title = LaunchAgentManager.isInstalled ? "Remove from Login Items" : "Start at Login"

        autoUpdatesItem.state = .off
        autoUpdatesItem.title = engine.config.autoUpdateEnabled ? "Disable Automatic Updates" : "Enable Automatic Updates"

        checkForUpdatesItem.title = isCheckingForUpdates ? "Checking for Updates…" : "Check for Updates"
        checkForUpdatesItem.isEnabled = !isCheckingForUpdates
    }

    private func updateStatusIcon(for state: EngineState) {
        let accessibilityLabel: String
        switch state {
        case .monitoring, .holdingAwake:
            accessibilityLabel = "Perceptor is Running"
        case .paused, .dormantNeverSleep, .noCameraClamshell, .needsPermission, .needsEnrollment:
            accessibilityLabel = "Perceptor is Inactive"
        }

        guard let button = statusItem.button else { return }
        let image = makePerceptorMenuIcon(for: state)
        image.accessibilityDescription = accessibilityLabel
        button.image = image
        button.title = ""
        button.toolTip = accessibilityLabel
    }

    /// Draws the Perceptor icon (rising dome over rounded display bar) as a crisp 18x18 template image
    /// matching AppIcon.icns so it renders sharply at all Retina scales in Light & Dark menu bars.
    private func makePerceptorMenuIcon(for state: EngineState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let strokeWidth: CGFloat = 1.35

            // Upper dome (half-circle hovering above the display bar)
            let domeCenter = NSPoint(x: 9.0, y: 8.9)
            let domeRadius: CGFloat = 4.65
            let domePath = NSBezierPath()
            domePath.appendArc(
                withCenter: domeCenter,
                radius: domeRadius,
                startAngle: 0,
                endAngle: 180,
                clockwise: false
            )
            domePath.close()
            domePath.lineWidth = strokeWidth
            domePath.lineJoinStyle = .round

            // Lower rounded-pill display plane
            let barRect = NSRect(x: 1.8, y: 3.6, width: 14.4, height: 3.5)
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.75, yRadius: 1.75)
            barPath.lineWidth = strokeWidth

            switch state {
            case .monitoring:
                // Mirrors AppIcon.icns: solid luminous dome + crisp outlined frosted bar
                NSColor.black.setFill()
                domePath.fill()
                NSColor.black.setStroke()
                barPath.stroke()

            case .holdingAwake:
                // Lit up: both dome and display bar filled
                NSColor.black.setFill()
                domePath.fill()
                barPath.fill()

            case .paused, .dormantNeverSleep:
                // Resting / inactive: clean outlined dome + bar
                NSColor.black.withAlphaComponent(0.65).setStroke()
                domePath.stroke()
                barPath.stroke()

            case .noCameraClamshell, .needsPermission, .needsEnrollment:
                // Outlined Perceptor icon + small attention dot in top-right
                NSColor.black.setStroke()
                domePath.stroke()
                barPath.stroke()
                let dotRect = NSRect(x: 13.4, y: 12.6, width: 3.2, height: 3.2)
                NSColor.black.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }

            return true
        }
        image.isTemplate = true
        return image
    }

    private func simpleCheckResult(_ status: EngineStatus) -> String {
        if status.state == .dormantNeverSleep {
            return "Display sleep off"
        }
        guard status.lastCheckAt != nil || status.lastSignal != .idle else {
            return "None"
        }
        switch status.lastSignal {
        case .trackpad: return "Trackpad"
        case .imu: return "Motion"
        case .vision: return "Vision"
        case .audio: return "Audio"
        case .manualOverride: return "Keep Awake"
        case .idle: return "None"
        case .externalAssertion: return "App keeping awake"
        case .locked: return "Screen locked"
        case .displayAsleep: return "Display asleep"
        case .noCameraClamshell: return "No camera"
        case .cameraPermissionDenied: return "Permission needed"
        case .ownerNotEnrolled: return "Face not enrolled"
        case .cameraInUse: return "Camera in use"
        case .paused: return "Paused"
        case .neverSleep: return "Display sleep off"
        case .error: return "Failed"
        }
    }

    // MARK: - Actions

    @objc private func togglePause() {
        engine.updateConfig { cfg in
            cfg.paused.toggle()
        }
        refresh()
    }

    @objc private func toggleManualKeepAwake() {
        let currentlyEnabled = engine.config.manualKeepAwake
        if !currentlyEnabled {
            let suppressed = UserDefaults.standard.bool(forKey: Self.suppressKeepAwakeAlertKey)
            if !suppressed {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "Keep Awake"
                alert.informativeText = "Perceptor will keep your Mac awake until you manually turn this option off."
                alert.addButton(withTitle: "Continue")
                alert.addButton(withTitle: "Cancel")
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Don't show this again"
                alert.suppressionButton?.state = .on

                let response = alert.runModal()
                guard response == .alertFirstButtonReturn else { return }
                if alert.suppressionButton?.state == .on {
                    UserDefaults.standard.set(true, forKey: Self.suppressKeepAwakeAlertKey)
                }
            }
        }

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
        guard KeychainStore.hasOwnerProfile() else { return }
        engine.updateConfig { cfg in
            cfg.ownerOnly.toggle()
        }
        refresh()
    }

    func promptFirstRunEnrollmentIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard !KeychainStore.hasOwnerProfile() else { return }
            self.enrollFace()
        }
    }

    @objc private func enrollFace() {
        guard !isEnrolling && !isCheckingNow else { return }

        NSApp.activate(ignoringOtherApps: true)
        let prompt = NSAlert()
        prompt.alertStyle = .informational
        prompt.messageText = "Enable Owner Only"
        prompt.informativeText = "Perceptor can keep your machine awake only when you're using it.\n\nPerceptor extracts 5 features about your face and uses them to determine if you're using your machine. All data remains local. No images are ever saved anywhere."
        prompt.addButton(withTitle: "Start Enrollment")
        prompt.addButton(withTitle: "Cancel")

        guard prompt.runModal() == .alertFirstButtonReturn else { return }

        isEnrolling = true
        render(status: engine.currentStatus())

        workQueue.async { [weak self] in
            guard let self else { return }
            let response = self.visionRunner.runEnroll(samples: 5)
            if response.success {
                self.engine.updateConfig { cfg in
                    cfg.ownerOnly = true
                }
            }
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
                    resultAlert.informativeText = "Captured \(response.sampleCount) local feature vectors using \(cam). Zero images were written to disk.\n\nOwner Only is ready."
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
            engine.updateConfig { cfg in
                cfg.ownerOnly = false
            }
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
                try LaunchAgentManager.removeFromLoginItems()
            } else {
                try LaunchAgentManager.installForLogin()
            }
            refresh()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could Not Update Login Items"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    @objc private func toggleAutoUpdates() {
        var enabled = false
        engine.updateConfig { cfg in
            cfg.autoUpdateEnabled.toggle()
            enabled = cfg.autoUpdateEnabled
        }
        updateManager.syncAutomaticUpdatesSchedule(enabled: enabled)
        refresh()
    }

    @objc private func checkForUpdates() {
        guard !isCheckingForUpdates else { return }
        isCheckingForUpdates = true
        refresh()

        updateManager.checkForUpdates(interactive: true) { [weak self] _ in
            guard let self else { return }
            self.isCheckingForUpdates = false
            self.refresh()
        }
    }

    @objc private func uninstallApp() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Uninstall Perceptor?"
        alert.informativeText = "This will stop Perceptor, remove it from Login Items, delete your local settings and enrolled face data, and move Perceptor.app to the Trash."
        let uninstallButton = alert.addButton(withTitle: "Uninstall")
        uninstallButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // 1. Stop engine & guarantee SPU sensors are reset to 0 Hz
        engine.stop()
        HardwareProbe.resetAllSPUAccelGyro()

        // 2. Remove Login Item LaunchAgent
        try? LaunchAgentManager.uninstall()

        // 3. Remove local config, enrolled face vectors, and CLI symlink
        let fm = FileManager.default
        let appSupportDir = PerceptorConfig.defaultConfigURL.deletingLastPathComponent()
        if fm.fileExists(atPath: appSupportDir.path) {
            try? fm.removeItem(at: appSupportDir)
        }
        let cliLink = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/perceptor")
        if fm.fileExists(atPath: cliLink.path) || (try? fm.attributesOfItem(atPath: cliLink.path)) != nil {
            try? fm.removeItem(at: cliLink)
        }

        // 4. Move installed Perceptor.app bundle(s) to Trash
        var appURLs: [URL] = []
        let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath()
        if bundleURL.pathExtension == "app" {
            appURLs.append(bundleURL)
        }
        for candidate in [
            URL(fileURLWithPath: "/Applications/Perceptor.app"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Perceptor.app"),
        ] {
            let resolved = candidate.resolvingSymlinksInPath()
            if fm.fileExists(atPath: resolved.path) && !appURLs.contains(resolved) {
                appURLs.append(resolved)
            }
        }
        for appURL in appURLs {
            try? fm.trashItem(at: appURL, resultingItemURL: nil)
        }

        // 5. Clear preferences & camera TCC after AppKit finishes teardown
        let bundleID = Bundle.main.bundleIdentifier ?? "com.shreyash.perceptor"
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        UserDefaults.standard.synchronize()

        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/bin/sh")
        cleanup.arguments = [
            "-c",
            "sleep 0.5; defaults delete '\(bundleID)' 2>/dev/null || true; rm -f \"$HOME/Library/Preferences/\(bundleID).plist\" 2>/dev/null || true; tccutil reset Camera '\(bundleID)' 2>/dev/null || true"
        ]
        try? cleanup.run()

        NSApp.terminate(nil)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
