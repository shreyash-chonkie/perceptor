import AppKit
import Foundation
import PerceptorCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let visionRunner = VisionRunner()
    private let engine: PerceptorEngine
    private var statusBarController: StatusBarController?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []
    private var signalSources: [DispatchSourceSignal] = []

    override init() {
        self.engine = PerceptorEngine(
            config: .load(),
            powerMonitor: PowerMonitor(),
            visionRunner: visionRunner
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        HardwareProbe.resetAllSPUAccelGyro()
        installSignalHandlers()

        statusBarController = StatusBarController(engine: engine, visionRunner: visionRunner)
        registerTopologyNotifications()
        engine.start()

        // Request camera permission upfront at launch (never mid-reading) if Camera Fallback is enabled.
        if engine.config.cameraFallbackEnabled {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                if let cams = self.visionRunner.queryCameras() {
                    if cams.authorizationStatus == 0 {
                        let perm = self.visionRunner.requestCameraPermission(timeoutSeconds: 60.0)
                        self.engine.handleTopologyChange()
                        self.statusBarController?.updateCameraAuthStatus(perm?.status)
                    } else {
                        self.statusBarController?.updateCameraAuthStatus(cams.authorizationStatus)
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

    private func cleanup() {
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
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleTopologyEvent()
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
