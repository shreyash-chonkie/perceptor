import AppKit
import Darwin
import Foundation
import PerceptorCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let didAutoEnableStartAtLoginKey = "com.shreyash.perceptor.didAutoEnableStartAtLogin"
    private static let didShowFirstRunEnrollPromptKey = "com.shreyash.perceptor.didShowFirstRunEnrollPrompt"

    private let visionRunner = VisionRunner()
    private let engine: PerceptorEngine
    private let updateManager: UpdateManager
    private var statusBarController: StatusBarController?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var instanceLockFD: Int32 = -1

    override init() {
        let eng = PerceptorEngine(
            config: .load(),
            powerMonitor: PowerMonitor(),
            visionRunner: visionRunner
        )
        self.engine = eng
        self.updateManager = UpdateManager(engine: eng)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Strict single-instance guard so macOS never shows duplicate Perceptor menu bar icons.
        guard acquireSingleInstanceLock() else {
            NSApp.terminate(nil)
            return
        }

        HardwareProbe.resetAllSPUAccelGyro()
        installSignalHandlers()

        // Enable "Start at Login" by default on first launch (without spawning a duplicate instance).
        autoEnableStartAtLoginIfFirstRun()

        statusBarController = StatusBarController(
            engine: engine,
            visionRunner: visionRunner,
            updateManager: updateManager
        )
        registerTopologyNotifications()
        engine.start()
        updateManager.syncAutomaticUpdatesSchedule(enabled: engine.config.autoUpdateEnabled)

        // Request camera permission upfront at launch (never mid-reading) if Camera Fallback is enabled.
        if engine.config.cameraFallbackEnabled {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                if let cams = self.visionRunner.queryCameras() {
                    let finalStatus: Int
                    if cams.authorizationStatus == 0 {
                        let perm = self.visionRunner.requestCameraPermission(timeoutSeconds: 60.0)
                        self.engine.handleTopologyChange()
                        finalStatus = perm?.status ?? 0
                        self.statusBarController?.updateCameraAuthStatus(finalStatus)
                    } else {
                        finalStatus = cams.authorizationStatus
                        self.statusBarController?.updateCameraAuthStatus(finalStatus)
                    }

                    // On first install, nudge the user to enroll their face once camera access is granted.
                    if finalStatus == 3,
                       !KeychainStore.hasOwnerProfile(),
                       !UserDefaults.standard.bool(forKey: Self.didShowFirstRunEnrollPromptKey) {
                        UserDefaults.standard.set(true, forKey: Self.didShowFirstRunEnrollPromptKey)
                        self.statusBarController?.promptFirstRunEnrollmentIfNeeded()
                    }
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanup()
    }

    func shutdownForSignal() {
        cleanup()
        NSApp.terminate(nil)
    }

    private func acquireSingleInstanceLock() -> Bool {
        let dir = PerceptorConfig.defaultConfigURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = dir.appendingPathComponent(".instance.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        instanceLockFD = fd
        return true
    }

    private func releaseSingleInstanceLock() {
        if instanceLockFD >= 0 {
            flock(instanceLockFD, LOCK_UN)
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    private func autoEnableStartAtLoginIfFirstRun() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.didAutoEnableStartAtLoginKey) else { return }
        defaults.set(true, forKey: Self.didAutoEnableStartAtLoginKey)

        // Only auto-install when launched from an actual .app bundle
        if Bundle.main.bundleURL.pathExtension == "app", !LaunchAgentManager.isInstalled {
            try? LaunchAgentManager.installForLogin()
        }
    }

    private func cleanup() {
        updateManager.stopAutomaticChecks()

        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let defaultCenter = NotificationCenter.default
        for observer in defaultObservers {
            defaultCenter.removeObserver(observer)
        }
        defaultObservers.removeAll()

        engine.stop()
        HardwareProbe.resetAllSPUAccelGyro()
        releaseSingleInstanceLock()
    }

    private func registerTopologyNotifications() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wsNames: [NSNotification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
        ]
        for name in wsNames {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.handleTopologyEvent()
                if note.name == NSWorkspace.didWakeNotification {
                    self?.updateManager.handleSystemWake()
                }
            }
            workspaceObservers.append(token)
        }

        let displayToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleTopologyEvent()
        }
        defaultObservers.append(displayToken)
    }

    private func handleTopologyEvent() {
        engine.handleTopologyChange()
        statusBarController?.refresh()
    }

    private func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.shutdownForSignal()
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
