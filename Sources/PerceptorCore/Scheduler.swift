import Foundation
import Darwin
import SystemConfiguration
import notify

private final class DynamicStoreObserverBox {
    weak var engine: PerceptorEngine?
    init(engine: PerceptorEngine) {
        self.engine = engine
    }
}

private let powerSettingsStoreCallback: SCDynamicStoreCallBack = { _, _, info in
    guard let info = info else { return }
    let box = Unmanaged<DynamicStoreObserverBox>.fromOpaque(info).takeUnretainedValue()
    box.engine?.handlePowerSettingsChangedFromStore()
}

public final class PerceptorEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.shreyash.perceptor.engine", qos: .utility)
    private let stateLock = NSLock()

    private var _config: PerceptorConfig
    private var _onStatusChange: ((EngineStatus) -> Void)?
    private var _latestStatus: EngineStatus

    private let powerMonitor: PowerMonitor
    private let visionRunner: VisionRunner

    private var timer: DispatchSourceTimer?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var dynamicStore: SCDynamicStore?
    private var dynamicStoreBox: DynamicStoreObserverBox?
    private var powerSourceNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var isRunning: Bool = false

    // Reading-hold tracking (since IOPMAssertionDeclareUserActivity does not reset HIDIdleTime)
    private var lastHoldDeclarationAt: Date?
    private var hidIdleAtLastDeclaration: Double?
    private var lastKnownCameraName: String?

    public var config: PerceptorConfig {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _config
        }
        set {
            stateLock.lock()
            _config = newValue
            stateLock.unlock()
            queue.async { [weak self] in
                self?.rescheduleLocked()
            }
        }
    }

    public var onStatusChange: ((EngineStatus) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onStatusChange
        }
        set {
            stateLock.lock()
            _onStatusChange = newValue
            stateLock.unlock()
        }
    }

    public init(
        config: PerceptorConfig = .load(),
        powerMonitor: PowerMonitor = PowerMonitor(),
        visionRunner: VisionRunner = VisionRunner()
    ) {
        self._config = config
        self.powerMonitor = powerMonitor
        self.visionRunner = visionRunner

        let clamshell = HardwareProbe.readClamshellState()
        let displaySleep = powerMonitor.displaySleepTimeoutSeconds()
        let hidIdle = powerMonitor.hidIdleSeconds()
        let powerSource = powerMonitor.currentPowerSource()
        let ownerEnrolled = KeychainStore.hasOwnerProfile()

        let initialState: EngineState
        let initialSignal: CheckSignal
        let initialDetail: String
        if config.paused {
            initialState = .paused
            initialSignal = .paused
            initialDetail = "Monitoring paused"
        } else if config.manualKeepAwake {
            initialState = .holdingAwake
            initialSignal = .manualOverride
            initialDetail = "Manual Keep Awake active"
        } else if displaySleep <= 0 {
            initialState = .dormantNeverSleep
            initialSignal = .neverSleep
            initialDetail = "Display sleep is set to Never"
        } else {
            initialState = .monitoring
            initialSignal = .idle
            initialDetail = "Waiting for idle threshold"
        }

        self._latestStatus = EngineStatus(
            state: initialState,
            mode: clamshell.isClamshell ? .clamshell : .laptop,
            lastSignal: initialSignal,
            lastCheckAt: nil,
            lastCheckDetail: initialDetail,
            nextCheckInSeconds: nil,
            displaySleepSeconds: displaySleep,
            hidIdleSeconds: hidIdle,
            powerSource: powerSource,
            ownerEnrolled: ownerEnrolled,
            ownerOnlyEnabled: config.ownerOnly,
            paused: config.paused,
            manualKeepAwake: config.manualKeepAwake,
            cameraFallbackEnabled: config.cameraFallbackEnabled,
            activeCameraName: nil
        )
    }

    deinit {
        stop()
    }

    /// Computes `(leadSeconds, triggerIdleSeconds)` for a given `displaySleepSeconds` and `leadTimeSeconds`.
    /// - `lead = min(leadTimeSeconds, max(5.0, displaySleep * 0.25))`
    /// - `triggerIdle = max(10.0, displaySleep - lead)`
    public static func computeScheduleParameters(
        displaySleepSeconds: Double,
        leadTimeSeconds: Double
    ) -> (leadSeconds: Double, triggerIdleSeconds: Double) {
        let clampedLead = min(leadTimeSeconds, max(5.0, displaySleepSeconds * 0.25))
        let triggerIdle = max(10.0, displaySleepSeconds - clampedLead)
        return (leadSeconds: clampedLead, triggerIdleSeconds: triggerIdle)
    }

    /// Computes how many seconds until the next attention check should run.
    /// - Returns `nil` when `displaySleepSeconds <= 0` (Display Sleep is set to Never — dormant, no check scheduled).
    /// - Returns `0` when a check is due immediately.
    public static func computeNextCheckDelay(
        displaySleepSeconds: Double,
        leadTimeSeconds: Double,
        hidIdleSeconds: Double,
        lastHoldDeclarationAt: Date?,
        hidIdleAtLastDeclaration: Double?,
        now: Date = Date()
    ) -> Double? {
        guard displaySleepSeconds > 0 else {
            return nil
        }

        let (_, triggerIdle) = computeScheduleParameters(
            displaySleepSeconds: displaySleepSeconds,
            leadTimeSeconds: leadTimeSeconds
        )

        // If user moved mouse / typed since our last hold declaration, exit reading-hold mode.
        if let lastHold = lastHoldDeclarationAt {
            let hidDropped: Bool
            if let priorIdle = hidIdleAtLastDeclaration {
                hidDropped = hidIdleSeconds < max(0.0, priorIdle - 1.0)
            } else {
                hidDropped = hidIdleSeconds < triggerIdle
            }

            if !hidDropped && hidIdleSeconds >= triggerIdle {
                let elapsed = max(0.0, now.timeIntervalSince(lastHold))
                return max(0.0, triggerIdle - elapsed)
            }
        }

        if hidIdleSeconds >= triggerIdle {
            return 0.0
        }
        return max(1.0, triggerIdle - hidIdleSeconds)
    }

    public func start() {
        queue.sync {
            guard !isRunning else { return }
            isRunning = true
            HardwareProbe.resetAllSPUAccelGyro()
            installSignalHandlersLocked()
            installPowerSettingsObserversLocked()
            refreshCameraMetadataLocked()
            rescheduleLocked()
        }
    }

    public func stop() {
        queue.sync {
            cancelTimerLocked()
            cancelPowerSettingsObserversLocked()
            cancelSignalHandlersLocked()
            isRunning = false
            lastHoldDeclarationAt = nil
            hidIdleAtLastDeclaration = nil
            HardwareProbe.resetAllSPUAccelGyro()
        }
    }

    public func updateConfig(_ mutate: (inout PerceptorConfig) -> Void) {
        stateLock.lock()
        mutate(&_config)
        let updated = _config
        stateLock.unlock()

        try? updated.save()

        queue.async { [weak self] in
            guard let self = self else { return }
            if updated.paused || !updated.manualKeepAwake {
                self.lastHoldDeclarationAt = nil
                self.hidIdleAtLastDeclaration = nil
            }
            self.rescheduleLocked()
        }
    }

    @discardableResult
    public func runImmediateCheck() -> EngineStatus {
        return queue.sync {
            let status = executeCheckLocked(bypassIdleThreshold: true)
            if isRunning {
                rescheduleLocked(preserveCurrentStatus: true)
            }
            return status
        }
    }

    public func currentStatus() -> EngineStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _latestStatus
    }

    /// Re-reads live `displaySleep`, `hidIdle`, `powerSource`, and clamps/reschedules if power settings changed.
    /// Ideal for menu bar `menuWillOpen` so the user always sees fresh countdowns and live settings.
    public func refreshStatusSnapshot() -> EngineStatus {
        return queue.sync {
            let prev = currentStatus()
            let cfg = currentConfigSnapshot()
            let clamshell = HardwareProbe.readClamshellState()
            let mode: HardwareMode = clamshell.isClamshell ? .clamshell : .laptop
            let displaySleep = powerMonitor.displaySleepTimeoutSeconds()
            let hidIdle = powerMonitor.hidIdleSeconds()
            let powerSource = powerMonitor.currentPowerSource()
            let ownerEnrolled = KeychainStore.hasOwnerProfile()

            let timeoutChanged = abs(displaySleep - prev.displaySleepSeconds) > 0.5
            let powerSourceChanged = powerSource != prev.powerSource
            let modeChanged = mode != prev.mode
            let dormantMismatch = !cfg.paused && !cfg.manualKeepAwake && ((displaySleep <= 0) != (prev.state == .dormantNeverSleep))

            if timeoutChanged || powerSourceChanged || modeChanged || dormantMismatch {
                rescheduleLocked(notify: false)
                return currentStatus()
            }

            // Clear reading-hold state if user interacted with HID
            if let priorIdle = hidIdleAtLastDeclaration, hidIdle < max(0.0, priorIdle - 1.0) {
                lastHoldDeclarationAt = nil
                hidIdleAtLastDeclaration = nil
                if isRunning {
                    rescheduleLocked(notify: false)
                    return currentStatus()
                }
            }

            let nextDelay: Double?
            if !isRunning || cfg.paused {
                nextDelay = nil
            } else if cfg.manualKeepAwake {
                if let rawDelay = Self.computeNextCheckDelay(
                    displaySleepSeconds: displaySleep,
                    leadTimeSeconds: cfg.leadTimeSeconds,
                    hidIdleSeconds: hidIdle,
                    lastHoldDeclarationAt: lastHoldDeclarationAt,
                    hidIdleAtLastDeclaration: hidIdleAtLastDeclaration
                ) {
                    nextDelay = max(1.0, rawDelay)
                } else {
                    nextDelay = 60.0
                }
            } else if let rawDelay = Self.computeNextCheckDelay(
                displaySleepSeconds: displaySleep,
                leadTimeSeconds: cfg.leadTimeSeconds,
                hidIdleSeconds: hidIdle,
                lastHoldDeclarationAt: lastHoldDeclarationAt,
                hidIdleAtLastDeclaration: hidIdleAtLastDeclaration
            ) {
                nextDelay = max(1.0, rawDelay)
            } else {
                nextDelay = nil
            }

            let refreshed = EngineStatus(
                state: prev.state,
                mode: mode,
                lastSignal: prev.lastSignal,
                lastCheckAt: prev.lastCheckAt,
                lastCheckDetail: prev.lastCheckDetail,
                nextCheckInSeconds: nextDelay,
                displaySleepSeconds: displaySleep,
                hidIdleSeconds: hidIdle,
                powerSource: powerSource,
                ownerEnrolled: ownerEnrolled,
                ownerOnlyEnabled: cfg.ownerOnly,
                paused: cfg.paused,
                manualKeepAwake: cfg.manualKeepAwake,
                cameraFallbackEnabled: cfg.cameraFallbackEnabled,
                activeCameraName: lastKnownCameraName ?? prev.activeCameraName
            )
            publishStatus(refreshed, notify: false)
            return refreshed
        }
    }

    public func handleTopologyChange() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.lastHoldDeclarationAt = nil
            self.hidIdleAtLastDeclaration = nil
            self.refreshCameraMetadataLocked()
            self.rescheduleLocked()
        }
    }

    fileprivate func handlePowerSettingsChangedFromStore() {
        // Delivered directly on `queue` via SCDynamicStoreSetDispatchQueue.
        guard isRunning else { return }
        rescheduleLocked()
    }

    // MARK: - Live Power Settings Observers (SCDynamicStore + Darwin notify)

    private func installPowerSettingsObserversLocked() {
        cancelPowerSettingsObserversLocked()

        // 1. SCDynamicStore watching PowerManagement CurrentSettings (fires immediately on pmset / System Settings / AC<->Battery changes)
        let box = DynamicStoreObserverBox(engine: self)
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        if let store = SCDynamicStoreCreate(
            kCFAllocatorDefault,
            "com.shreyash.perceptor.power-observer" as CFString,
            powerSettingsStoreCallback,
            &context
        ) {
            let keys = ["State:/IOKit/PowerManagement/CurrentSettings"] as CFArray
            if SCDynamicStoreSetNotificationKeys(store, keys, nil),
               SCDynamicStoreSetDispatchQueue(store, queue) {
                self.dynamicStoreBox = box
                self.dynamicStore = store
            }
        }

        // 2. Darwin notify belt-and-suspenders for AC <-> Battery power source switches
        var token: Int32 = NOTIFY_TOKEN_INVALID
        let status = notify_register_dispatch(
            "com.apple.system.powersources.source",
            &token,
            queue
        ) { [weak self] _ in
            guard let self = self, self.isRunning else { return }
            self.rescheduleLocked()
        }
        if status == NOTIFY_STATUS_OK {
            powerSourceNotifyToken = token
        }
    }

    private func cancelPowerSettingsObserversLocked() {
        if let store = dynamicStore {
            SCDynamicStoreSetDispatchQueue(store, nil)
            dynamicStore = nil
        }
        dynamicStoreBox = nil

        if powerSourceNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(powerSourceNotifyToken)
            powerSourceNotifyToken = NOTIFY_TOKEN_INVALID
        }
    }

    // MARK: - Signal Cleanup

    private func installSignalHandlersLocked() {
        cancelSignalHandlersLocked()

        let handleSignal: () -> Void = { [weak self] in
            HardwareProbe.resetAllSPUAccelGyro()
            self?.stop()
        }

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global(qos: .userInitiated))
        intSrc.setEventHandler(handler: handleSignal)
        intSrc.resume()
        sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global(qos: .userInitiated))
        termSrc.setEventHandler(handler: handleSignal)
        termSrc.resume()
        sigTermSource = termSrc
    }

    private func cancelSignalHandlersLocked() {
        sigIntSource?.cancel()
        sigIntSource = nil
        sigTermSource?.cancel()
        sigTermSource = nil
    }

    // MARK: - Scheduling Loop

    private func cancelTimerLocked() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    private func refreshCameraMetadataLocked() {
        if let cameras = visionRunner.queryCameras(timeoutSeconds: 3.0) {
            lastKnownCameraName = cameras.selectedCamera?.name
        }
    }

    private func rescheduleLocked(preserveCurrentStatus: Bool = false, notify: Bool = true) {
        cancelTimerLocked()

        let cfg = currentConfigSnapshot()
        let clamshell = HardwareProbe.readClamshellState()
        let mode: HardwareMode = clamshell.isClamshell ? .clamshell : .laptop
        let displaySleep = powerMonitor.displaySleepTimeoutSeconds()
        let hidIdle = powerMonitor.hidIdleSeconds()
        let powerSource = powerMonitor.currentPowerSource()
        let ownerEnrolled = KeychainStore.hasOwnerProfile()

        if cfg.paused {
            publishStatus(EngineStatus(
                state: .paused,
                mode: mode,
                lastSignal: .paused,
                lastCheckAt: currentStatus().lastCheckAt,
                lastCheckDetail: "Monitoring paused",
                nextCheckInSeconds: nil,
                displaySleepSeconds: displaySleep,
                hidIdleSeconds: hidIdle,
                powerSource: powerSource,
                ownerEnrolled: ownerEnrolled,
                ownerOnlyEnabled: cfg.ownerOnly,
                paused: true,
                manualKeepAwake: cfg.manualKeepAwake,
                cameraFallbackEnabled: cfg.cameraFallbackEnabled,
                activeCameraName: lastKnownCameraName
            ), notify: notify)
            return
        }

        // Display Sleep = Never: go truly dormant with NO periodic timer wakeups!
        if !cfg.manualKeepAwake && displaySleep <= 0 {
            lastHoldDeclarationAt = nil
            hidIdleAtLastDeclaration = nil
            publishStatus(EngineStatus(
                state: .dormantNeverSleep,
                mode: mode,
                lastSignal: .neverSleep,
                lastCheckAt: currentStatus().lastCheckAt,
                lastCheckDetail: "Display sleep is set to Never",
                nextCheckInSeconds: nil,
                displaySleepSeconds: displaySleep,
                hidIdleSeconds: hidIdle,
                powerSource: powerSource,
                ownerEnrolled: ownerEnrolled,
                ownerOnlyEnabled: cfg.ownerOnly,
                paused: false,
                manualKeepAwake: false,
                cameraFallbackEnabled: cfg.cameraFallbackEnabled,
                activeCameraName: lastKnownCameraName
            ), notify: notify)
            return
        }

        // Clear reading-hold state immediately if user interacted with HID.
        if let priorIdle = hidIdleAtLastDeclaration, hidIdle < max(0.0, priorIdle - 1.0) {
            lastHoldDeclarationAt = nil
            hidIdleAtLastDeclaration = nil
        }

        let rawDelay = Self.computeNextCheckDelay(
            displaySleepSeconds: displaySleep,
            leadTimeSeconds: cfg.leadTimeSeconds,
            hidIdleSeconds: hidIdle,
            lastHoldDeclarationAt: lastHoldDeclarationAt,
            hidIdleAtLastDeclaration: hidIdleAtLastDeclaration
        )

        // Manual Keep Awake when displaySleep == 0 still keeps a gentle 60s pulse; normal mode always has rawDelay != nil here.
        let effectiveDelay = max(1.0, rawDelay ?? 60.0)

        if isRunning {
            let newTimer = DispatchSource.makeTimerSource(queue: queue)
            newTimer.schedule(deadline: .now() + effectiveDelay, leeway: .milliseconds(250))
            newTimer.setEventHandler { [weak self] in
                self?.timerFiredLocked()
            }
            newTimer.resume()
            timer = newTimer
        }

        let prev = currentStatus()
        let nextState: EngineState
        let nextDetail: String
        let nextSignal: CheckSignal

        if preserveCurrentStatus && prev.state != .dormantNeverSleep {
            nextState = prev.state
            nextDetail = prev.lastCheckDetail
            nextSignal = prev.lastSignal
        } else if cfg.manualKeepAwake {
            nextState = .holdingAwake
            nextDetail = "Manual Keep Awake active"
            nextSignal = .manualOverride
        } else if prev.state == .dormantNeverSleep {
            // Transitioned out of Display Sleep = Never back to a finite timeout
            nextState = .monitoring
            nextDetail = "Waiting for idle threshold"
            nextSignal = .idle
        } else if prev.state == .noCameraClamshell || prev.state == .needsPermission || prev.state == .needsEnrollment {
            if prev.state == .needsEnrollment && (!cfg.ownerOnly || ownerEnrolled) {
                nextState = .monitoring
                nextDetail = "Waiting for idle threshold"
                nextSignal = .idle
            } else if prev.state == .noCameraClamshell && !clamshell.isClamshell {
                nextState = .monitoring
                nextDetail = "Switched to Laptop mode"
                nextSignal = .idle
            } else {
                nextState = prev.state
                nextDetail = prev.lastCheckDetail
                nextSignal = prev.lastSignal
            }
        } else {
            nextState = (lastHoldDeclarationAt != nil) ? .holdingAwake : .monitoring
            nextDetail = prev.lastCheckAt == nil ? "Waiting for idle threshold" : prev.lastCheckDetail
            nextSignal = prev.lastSignal
        }

        publishStatus(EngineStatus(
            state: nextState,
            mode: mode,
            lastSignal: nextSignal,
            lastCheckAt: prev.lastCheckAt,
            lastCheckDetail: nextDetail,
            nextCheckInSeconds: isRunning ? effectiveDelay : nil,
            displaySleepSeconds: displaySleep,
            hidIdleSeconds: hidIdle,
            powerSource: powerSource,
            ownerEnrolled: ownerEnrolled,
            ownerOnlyEnabled: cfg.ownerOnly,
            paused: false,
            manualKeepAwake: cfg.manualKeepAwake,
            cameraFallbackEnabled: cfg.cameraFallbackEnabled,
            activeCameraName: lastKnownCameraName
        ), notify: notify)
    }

    private func timerFiredLocked() {
        let cfg = currentConfigSnapshot()
        guard isRunning, !cfg.paused else {
            rescheduleLocked()
            return
        }

        let displaySleep = powerMonitor.displaySleepTimeoutSeconds()
        if !cfg.manualKeepAwake && displaySleep <= 0 {
            rescheduleLocked()
            return
        }

        let hidIdle = powerMonitor.hidIdleSeconds()

        // If user interacted recently and isn't near threshold yet, just go back to sleep!
        if !cfg.manualKeepAwake {
            guard let remaining = Self.computeNextCheckDelay(
                displaySleepSeconds: displaySleep,
                leadTimeSeconds: cfg.leadTimeSeconds,
                hidIdleSeconds: hidIdle,
                lastHoldDeclarationAt: lastHoldDeclarationAt,
                hidIdleAtLastDeclaration: hidIdleAtLastDeclaration
            ) else {
                rescheduleLocked()
                return
            }

            if remaining > 1.5 {
                rescheduleLocked()
                return
            }
        }

        _ = executeCheckLocked(bypassIdleThreshold: false)
        rescheduleLocked(preserveCurrentStatus: true)
    }

    private func executeCheckLocked(bypassIdleThreshold: Bool) -> EngineStatus {
        let cfg = currentConfigSnapshot()
        let now = Date()
        let clamshell = HardwareProbe.readClamshellState()
        let mode: HardwareMode = clamshell.isClamshell ? .clamshell : .laptop
        let displaySleep = powerMonitor.displaySleepTimeoutSeconds()
        let hidIdle = powerMonitor.hidIdleSeconds()
        let powerSource = powerMonitor.currentPowerSource()

        func finish(
            state: EngineState,
            signal: CheckSignal,
            detail: String,
            cameraName: String? = lastKnownCameraName,
            heldAwake: Bool = false
        ) -> EngineStatus {
            if heldAwake {
                lastHoldDeclarationAt = now
                hidIdleAtLastDeclaration = hidIdle
            } else if signal != .manualOverride {
                lastHoldDeclarationAt = nil
                hidIdleAtLastDeclaration = nil
            }

            if let cam = cameraName {
                lastKnownCameraName = cam
            }

            let nextDelay: Double?
            if isRunning && !cfg.paused {
                if let raw = Self.computeNextCheckDelay(
                    displaySleepSeconds: displaySleep,
                    leadTimeSeconds: cfg.leadTimeSeconds,
                    hidIdleSeconds: hidIdle,
                    lastHoldDeclarationAt: lastHoldDeclarationAt,
                    hidIdleAtLastDeclaration: hidIdleAtLastDeclaration,
                    now: now
                ) {
                    nextDelay = max(1.0, raw)
                } else {
                    nextDelay = cfg.manualKeepAwake ? 60.0 : nil
                }
            } else {
                nextDelay = nil
            }

            let status = EngineStatus(
                state: state,
                mode: mode,
                lastSignal: signal,
                lastCheckAt: now,
                lastCheckDetail: detail,
                nextCheckInSeconds: nextDelay,
                displaySleepSeconds: displaySleep,
                hidIdleSeconds: hidIdle,
                powerSource: powerSource,
                ownerEnrolled: KeychainStore.hasOwnerProfile(),
                ownerOnlyEnabled: cfg.ownerOnly,
                paused: cfg.paused,
                manualKeepAwake: cfg.manualKeepAwake,
                cameraFallbackEnabled: cfg.cameraFallbackEnabled,
                activeCameraName: lastKnownCameraName
            )
            publishStatus(status)
            return status
        }

        if cfg.paused && !bypassIdleThreshold {
            return finish(state: .paused, signal: .paused, detail: "Monitoring paused")
        }

        // Manual Keep Awake: declare activity without touching sensors or camera
        if cfg.manualKeepAwake {
            _ = powerMonitor.declareUserActivity(reason: "Perceptor: manual keep awake")
            return finish(
                state: .holdingAwake,
                signal: .manualOverride,
                detail: "Manual Keep Awake active",
                heldAwake: true
            )
        }

        // Never run scheduled Stage 1 / Stage 2 checks when Display Sleep = Never
        if !bypassIdleThreshold && displaySleep <= 0 {
            return finish(
                state: .dormantNeverSleep,
                signal: .neverSleep,
                detail: "Display sleep is set to Never"
            )
        }

        // Stage 0: Zero-Cost Pre-Checks
        if powerMonitor.isScreenLockedOrOffConsole() {
            return finish(state: .monitoring, signal: .locked, detail: "Screen locked or off-console")
        }
        if powerMonitor.isAllDisplaysAsleep() {
            return finish(state: .monitoring, signal: .displayAsleep, detail: "All displays already asleep")
        }
        if !bypassIdleThreshold && powerMonitor.hasExternalDisplaySleepAssertion() {
            return finish(state: .monitoring, signal: .externalAssertion, detail: "External display-sleep assertion active")
        }

        // Stage 1: Non-Camera Sensors (Laptop mode only)
        if !clamshell.isClamshell {
            if HardwareProbe.checkMultitouchRestingContact(durationSeconds: 0.2) {
                _ = powerMonitor.declareUserActivity(reason: "Perceptor: trackpad resting contact")
                return finish(
                    state: .holdingAwake,
                    signal: .trackpad,
                    detail: "Trackpad resting touch detected (camera skipped)",
                    heldAwake: true
                )
            }

            let imu = HardwareProbe.sampleSPUAccelerometerRMS(durationSeconds: cfg.imuBurstSeconds)
            if imu.sampleCount > 0 && imu.rmsG > cfg.imuMotionThresholdG {
                _ = powerMonitor.declareUserActivity(reason: "Perceptor: laptop motion detected")
                let detail = String(
                    format: "IMU motion %.4fg > %.4fg (%d samples, camera skipped)",
                    imu.rmsG,
                    cfg.imuMotionThresholdG,
                    imu.sampleCount
                )
                return finish(
                    state: .holdingAwake,
                    signal: .imu,
                    detail: detail,
                    heldAwake: true
                )
            }
        }

        // Optional audio playback guard
        if cfg.keepAwakeWhileAudioPlaying && powerMonitor.isAudioOutputRunning() {
            _ = powerMonitor.declareUserActivity(reason: "Perceptor: audio output playing")
            return finish(
                state: .holdingAwake,
                signal: .audio,
                detail: "Audio output playing (camera skipped)",
                heldAwake: true
            )
        }

        // Stage 2: Ephemeral Vision Helper
        guard cfg.cameraFallbackEnabled else {
            return finish(
                state: .monitoring,
                signal: .idle,
                detail: "Sensors-only mode: no presence detected"
            )
        }

        let response = visionRunner.runCheck(config: cfg)
        let cameraName = response.metrics?.cameraName ?? lastKnownCameraName

        if response.attending {
            _ = powerMonitor.declareUserActivity(reason: "Perceptor: user attending display")
            return finish(
                state: .holdingAwake,
                signal: .vision,
                detail: formatVisionDetail(response: response, attending: true),
                cameraName: cameraName,
                heldAwake: true
            )
        }

        switch response.signal {
        case .noCameraClamshell:
            return finish(
                state: .noCameraClamshell,
                signal: .noCameraClamshell,
                detail: response.error ?? "No external physical camera in clamshell mode",
                cameraName: nil
            )
        case .ownerNotEnrolled:
            return finish(
                state: .needsEnrollment,
                signal: .ownerNotEnrolled,
                detail: response.error ?? "Owner-Only enabled: enroll your face first",
                cameraName: cameraName
            )
        case .cameraPermissionDenied:
            return finish(
                state: .needsPermission,
                signal: .cameraPermissionDenied,
                detail: response.error ?? "Camera permission denied in System Settings",
                cameraName: cameraName
            )
        case .cameraInUse:
            return finish(
                state: .monitoring,
                signal: .cameraInUse,
                detail: response.error ?? "Camera currently in use by another app",
                cameraName: cameraName
            )
        case .error:
            return finish(
                state: .monitoring,
                signal: .error,
                detail: response.error ?? "Vision check failed",
                cameraName: cameraName
            )
        default:
            return finish(
                state: .monitoring,
                signal: .idle,
                detail: formatVisionDetail(response: response, attending: false),
                cameraName: cameraName
            )
        }
    }

    private func formatVisionDetail(response: VisionCheckResponse, attending: Bool) -> String {
        guard let m = response.metrics else {
            return attending ? "Vision: attending" : (response.error ?? "Vision: not attending")
        }

        var parts: [String] = []
        if let yaw = m.yawDeg, let pitch = m.pitchDeg {
            parts.append(String(format: "yaw %.0f° pitch %.0f°", yaw, pitch))
        }
        if let l2 = m.ownerL2Distance {
            parts.append(String(format: "Owner L2 %.2f", l2))
        }
        if !attending, !m.reasons.isEmpty {
            parts.append(m.reasons.joined(separator: ", "))
        }

        if parts.isEmpty {
            return attending
                ? String(format: "Vision: attending (%.0fms cam)", m.cameraOnMs)
                : "Vision: no attentive face"
        }
        let prefix = attending ? "Vision" : "Not attending"
        return "\(prefix) (\(parts.joined(separator: ", ")))"
    }

    private func currentConfigSnapshot() -> PerceptorConfig {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _config
    }

    private func publishStatus(_ status: EngineStatus, notify: Bool = true) {
        stateLock.lock()
        _latestStatus = status
        let callback = notify ? _onStatusChange : nil
        stateLock.unlock()
        callback?(status)
    }
}
