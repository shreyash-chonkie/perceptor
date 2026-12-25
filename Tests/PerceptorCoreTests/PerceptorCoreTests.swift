import Foundation
@testable import PerceptorCore

#if canImport(XCTest)
import XCTest

final class PerceptorCoreTests: XCTestCase {
    func testConfigDefaults() throws { try PerceptorCoreTestSuite.testConfigDefaults() }
    func testConfigPersistenceRoundTrip() throws { try PerceptorCoreTestSuite.testConfigPersistenceRoundTrip() }
    func testConfigPartialJSONFallbackToDefaults() throws { try PerceptorCoreTestSuite.testConfigPartialJSONFallbackToDefaults() }
    func testOwnerProfileL2DistanceAndMinDistance() throws { try PerceptorCoreTestSuite.testOwnerProfileL2DistanceAndMinDistance() }
    func testKeychainStoreFileOverrideRoundTrip() throws { try PerceptorCoreTestSuite.testKeychainStoreFileOverrideRoundTrip() }
    func testLidAngleWrapNormalization() throws { try PerceptorCoreTestSuite.testLidAngleWrapNormalization() }
    func testSchedulerTriggerMath() throws { try PerceptorCoreTestSuite.testSchedulerTriggerMath() }
    func testSchedulerNextCheckDelayAndReadingHold() throws { try PerceptorCoreTestSuite.testSchedulerNextCheckDelayAndReadingHold() }
    func testSchedulerDormantWhenDisplaySleepIsNever() throws { try PerceptorCoreTestSuite.testSchedulerDormantWhenDisplaySleepIsNever() }
    func testEngineRefreshStatusSnapshotAndLifecycle() throws { try PerceptorCoreTestSuite.testEngineRefreshStatusSnapshotAndLifecycle() }
    func testCompute3DACRMS() throws { try PerceptorCoreTestSuite.testCompute3DACRMS() }
    func testVisionResponsesJSONRoundTrip() throws { try PerceptorCoreTestSuite.testVisionResponsesJSONRoundTrip() }
}
#else
@main
struct PerceptorCoreTestRunner {
    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("testConfigDefaults", PerceptorCoreTestSuite.testConfigDefaults),
            ("testConfigPersistenceRoundTrip", PerceptorCoreTestSuite.testConfigPersistenceRoundTrip),
            ("testConfigPartialJSONFallbackToDefaults", PerceptorCoreTestSuite.testConfigPartialJSONFallbackToDefaults),
            ("testOwnerProfileL2DistanceAndMinDistance", PerceptorCoreTestSuite.testOwnerProfileL2DistanceAndMinDistance),
            ("testKeychainStoreFileOverrideRoundTrip", PerceptorCoreTestSuite.testKeychainStoreFileOverrideRoundTrip),
            ("testLidAngleWrapNormalization", PerceptorCoreTestSuite.testLidAngleWrapNormalization),
            ("testSchedulerTriggerMath", PerceptorCoreTestSuite.testSchedulerTriggerMath),
            ("testSchedulerNextCheckDelayAndReadingHold", PerceptorCoreTestSuite.testSchedulerNextCheckDelayAndReadingHold),
            ("testSchedulerDormantWhenDisplaySleepIsNever", PerceptorCoreTestSuite.testSchedulerDormantWhenDisplaySleepIsNever),
            ("testEngineRefreshStatusSnapshotAndLifecycle", PerceptorCoreTestSuite.testEngineRefreshStatusSnapshotAndLifecycle),
            ("testCompute3DACRMS", PerceptorCoreTestSuite.testCompute3DACRMS),
            ("testVisionResponsesJSONRoundTrip", PerceptorCoreTestSuite.testVisionResponsesJSONRoundTrip),
        ]

        var passed = 0
        var failed = 0
        for (name, fn) in tests {
            do {
                try fn()
                print("PASS: \(name)")
                passed += 1
            } catch {
                fputs("FAIL: \(name) — \(error)\n", stderr)
                failed += 1
            }
        }

        print("Executed \(tests.count) tests: \(passed) passed, \(failed) failed.")
        if failed > 0 {
            exit(1)
        }
    }
}
#endif

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: Bool, _ message: String, file: StaticString = #file, line: UInt = #line) throws {
    if !condition {
        throw TestFailure(description: "\(file):\(line): \(message)")
    }
}

private func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) throws {
    if a != b {
        let extra = message.isEmpty ? "" : " (\(message))"
        throw TestFailure(description: "\(file):\(line): Expected \(a) == \(b)\(extra)")
    }
}

private func expectApprox(_ a: Double, _ b: Double, accuracy: Double, file: StaticString = #file, line: UInt = #line) throws {
    if abs(a - b) > accuracy {
        throw TestFailure(description: "\(file):\(line): Expected \(a) ≈ \(b) (±\(accuracy))")
    }
}

private func expectApproxFloat(_ a: Float, _ b: Float, accuracy: Float, file: StaticString = #file, line: UInt = #line) throws {
    if abs(a - b) > accuracy {
        throw TestFailure(description: "\(file):\(line): Expected \(a) ≈ \(b) (±\(accuracy))")
    }
}

enum PerceptorCoreTestSuite {
    // MARK: - PerceptorConfig Defaults & Persistence

    static func testConfigDefaults() throws {
        let cfg = PerceptorConfig()
        try expect(cfg.ownerOnly, "Owner-Only mode must default to true")
        try expect(cfg.cameraFallbackEnabled, "cameraFallbackEnabled should default to true")
        try expect(!cfg.paused, "paused should default to false")
        try expect(!cfg.manualKeepAwake, "manualKeepAwake should default to false")
        try expect(!cfg.keepAwakeWhileAudioPlaying, "keepAwakeWhileAudioPlaying should default to false")
        try expectApprox(cfg.leadTimeSeconds, 15.0, accuracy: 1e-6)
        try expectApprox(cfg.maxYawDegrees, 30.0, accuracy: 1e-6)
        try expectApprox(cfg.maxPitchDegrees, 25.0, accuracy: 1e-6)
        try expectApprox(cfg.minEAR, 0.16, accuracy: 1e-6)
        try expectApprox(cfg.minPupilY, 0.25, accuracy: 1e-6)
        try expectApprox(cfg.maxNoseMouthRatio, 0.65, accuracy: 1e-6)
        try expectApprox(cfg.minFaceHeight, 0.10, accuracy: 1e-6)
        try expectApproxFloat(cfg.minFaceConfidence, 0.50, accuracy: 1e-6)
        try expectApproxFloat(cfg.ownerL2Threshold, 0.55, accuracy: 1e-6)
        try expectApprox(cfg.imuBurstSeconds, 1.5, accuracy: 1e-6)
        try expectApprox(cfg.imuMotionThresholdG, 0.004, accuracy: 1e-6)
    }

    static func testConfigPersistenceRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("perceptor-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let url = tmpDir.appendingPathComponent("config.json")
        var cfg = PerceptorConfig()
        cfg.ownerOnly = false
        cfg.cameraFallbackEnabled = false
        cfg.keepAwakeWhileAudioPlaying = true
        cfg.leadTimeSeconds = 12.0
        cfg.ownerL2Threshold = 0.48

        try cfg.save(to: url)
        let loaded = PerceptorConfig.load(from: url)
        try expectEqual(loaded, cfg)
    }

    static func testConfigPartialJSONFallbackToDefaults() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("perceptor-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let url = tmpDir.appendingPathComponent("partial.json")
        try Data("{\"paused\": true}".utf8).write(to: url)

        let loaded = PerceptorConfig.load(from: url)
        try expect(loaded.paused, "paused should decode true")
        try expect(loaded.ownerOnly, "missing ownerOnly should default true")
        try expectApprox(loaded.leadTimeSeconds, 15.0, accuracy: 1e-6)
    }

    // MARK: - OwnerProfile L2 Distance

    static func testOwnerProfileL2DistanceAndMinDistance() throws {
        try expectApproxFloat(OwnerProfile.l2Distance([0, 0, 0], [3, 4, 0]), 5.0, accuracy: 1e-5)
        try expectApproxFloat(OwnerProfile.l2Distance([1, 2], [1, 2]), 0.0, accuracy: 1e-6)
        try expect(OwnerProfile.l2Distance([1, 2], [1]).isInfinite, "mismatched dims should return infinity")
        try expect(OwnerProfile.l2Distance([], []).isInfinite, "empty vectors should return infinity")

        let profile = OwnerProfile(
            version: 1,
            enrolledAt: Date(timeIntervalSince1970: 1_700_000_000),
            templates: [
                [1.0, 0.0, 0.0],
                [0.0, 1.0, 0.0],
                [0.1, 0.1, 0.0]
            ]
        )

        let dist = profile.minL2Distance(to: [0.1, 0.2, 0.0])
        try expect(dist != nil, "minL2Distance should be non-nil")
        try expectApproxFloat(dist!, 0.1, accuracy: 1e-5)

        let emptyProfile = OwnerProfile(templates: [])
        try expect(emptyProfile.minL2Distance(to: [0.1, 0.2, 0.0]) == nil, "empty templates -> nil")
        try expect(profile.minL2Distance(to: [0.1, 0.2]) == nil, "mismatched embedding dim -> nil")
    }

    // MARK: - KeychainStore (Isolated Test Override)

    static func testKeychainStoreFileOverrideRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("perceptor-kc-\(UUID().uuidString)", isDirectory: true)
        let overrideURL = tmpDir.appendingPathComponent("owner-profile.json")

        KeychainStore.testFileOverrideURL = overrideURL
        defer {
            KeychainStore.testFileOverrideURL = nil
            try? FileManager.default.removeItem(at: tmpDir)
        }

        try expect(
            KeychainStore.defaultProfileURL.path.hasSuffix("Application Support/Perceptor/owner-profile.json"),
            "defaultProfileURL must point to Application Support/Perceptor/owner-profile.json"
        )
        try expect(!KeychainStore.hasOwnerProfile(), "should not exist before save")
        try expect(KeychainStore.loadOwnerProfile() == nil, "load should be nil before save")

        let profile = OwnerProfile(
            version: 1,
            enrolledAt: Date(timeIntervalSince1970: 1_700_000_000),
            templates: [[0.25, -0.5, 0.75]]
        )
        try KeychainStore.saveOwnerProfile(profile)
        try expect(KeychainStore.hasOwnerProfile(), "should exist after save")

        // Verify strict local POSIX permissions: directory 0700, profile file 0600
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: tmpDir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try expectEqual(dirPerms & 0o777, 0o700, "owner profile directory must be 0700")

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: overrideURL.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try expectEqual(filePerms & 0o777, 0o600, "owner profile file must be 0600")

        let loaded = KeychainStore.loadOwnerProfile()
        try expectEqual(loaded?.version, 1)
        try expectEqual(loaded?.templates, [[0.25, -0.5, 0.75]])

        try KeychainStore.deleteOwnerProfile()
        try expect(!KeychainStore.hasOwnerProfile(), "should not exist after delete")
        try expect(KeychainStore.loadOwnerProfile() == nil, "load should be nil after delete")
    }

    // MARK: - Lid Angle Wrap Normalization

    static func testLidAngleWrapNormalization() throws {
        try expectApprox(ClamshellState.normalizeLidAngle(359.0), -1.0, accuracy: 1e-6)
        try expectApprox(ClamshellState.normalizeLidAngle(355.5), -4.5, accuracy: 1e-6)
        try expectApprox(ClamshellState.normalizeLidAngle(350.0), 350.0, accuracy: 1e-6)
        try expectApprox(ClamshellState.normalizeLidAngle(105.0), 105.0, accuracy: 1e-6)
        try expectApprox(ClamshellState.normalizeLidAngle(0.0), 0.0, accuracy: 1e-6)
    }

    // MARK: - Scheduler Trigger Math

    static func testSchedulerTriggerMath() throws {
        // 3-minute display sleep (180s), 15s lead -> trigger at 165s
        let s180 = PerceptorEngine.computeScheduleParameters(displaySleepSeconds: 180.0, leadTimeSeconds: 15.0)
        try expectApprox(s180.leadSeconds, 15.0, accuracy: 1e-6)
        try expectApprox(s180.triggerIdleSeconds, 165.0, accuracy: 1e-6)

        // 1-minute display sleep (60s), 15s lead -> 60 * 0.25 = 15s -> trigger at 45s
        let s60 = PerceptorEngine.computeScheduleParameters(displaySleepSeconds: 60.0, leadTimeSeconds: 15.0)
        try expectApprox(s60.leadSeconds, 15.0, accuracy: 1e-6)
        try expectApprox(s60.triggerIdleSeconds, 45.0, accuracy: 1e-6)

        // Very short display sleep (30s), 15s lead -> 30 * 0.25 = 7.5s -> trigger at 22.5s
        let s30 = PerceptorEngine.computeScheduleParameters(displaySleepSeconds: 30.0, leadTimeSeconds: 15.0)
        try expectApprox(s30.leadSeconds, 7.5, accuracy: 1e-6)
        try expectApprox(s30.triggerIdleSeconds, 22.5, accuracy: 1e-6)

        // Ultra-short display sleep (12s) -> lead clamped >= 5s, trigger clamped >= 10s
        let s12 = PerceptorEngine.computeScheduleParameters(displaySleepSeconds: 12.0, leadTimeSeconds: 15.0)
        try expectApprox(s12.leadSeconds, 5.0, accuracy: 1e-6)
        try expectApprox(s12.triggerIdleSeconds, 10.0, accuracy: 1e-6)
    }

    static func testSchedulerNextCheckDelayAndReadingHold() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_200)

        // Normal idle progression (displaySleep=180, trigger=165, idle=60 -> wait 105s)
        let d1 = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: 180,
            leadTimeSeconds: 15,
            hidIdleSeconds: 60,
            lastHoldDeclarationAt: nil,
            hidIdleAtLastDeclaration: nil,
            now: now
        )
        try expect(d1 != nil, "finite displaySleep should schedule a check")
        try expectApprox(d1!, 105.0, accuracy: 1e-6)

        // At threshold with no prior hold -> immediate (0s)
        let d2 = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: 180,
            leadTimeSeconds: 15,
            hidIdleSeconds: 165,
            lastHoldDeclarationAt: nil,
            hidIdleAtLastDeclaration: nil,
            now: now
        )
        try expect(d2 != nil, "finite displaySleep at threshold should return 0")
        try expectApprox(d2!, 0.0, accuracy: 1e-6)

        // Reading-hold active: declared 50s ago at hidIdle=165, now hidIdle=215 -> wait 115s
        let holdStart = now.addingTimeInterval(-50.0)
        let d3 = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: 180,
            leadTimeSeconds: 15,
            hidIdleSeconds: 215,
            lastHoldDeclarationAt: holdStart,
            hidIdleAtLastDeclaration: 165,
            now: now
        )
        try expect(d3 != nil, "reading-hold should schedule next re-check")
        try expectApprox(d3!, 115.0, accuracy: 1e-6)

        // User touched mouse (hidIdle dropped to 5s) -> exits reading-hold immediately, wait 160s
        let d4 = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: 180,
            leadTimeSeconds: 15,
            hidIdleSeconds: 5,
            lastHoldDeclarationAt: holdStart,
            hidIdleAtLastDeclaration: 165,
            now: now
        )
        try expect(d4 != nil, "post-HID reset should schedule check")
        try expectApprox(d4!, 160.0, accuracy: 1e-6)
    }

    static func testSchedulerDormantWhenDisplaySleepIsNever() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_200)

        let delayZero = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: 0,
            leadTimeSeconds: 15,
            hidIdleSeconds: 300,
            lastHoldDeclarationAt: nil,
            hidIdleAtLastDeclaration: nil,
            now: now
        )
        try expect(delayZero == nil, "displaySleepSeconds == 0 (Never) must return nil (no scheduled check)")

        let delayNeg = PerceptorEngine.computeNextCheckDelay(
            displaySleepSeconds: -1,
            leadTimeSeconds: 15,
            hidIdleSeconds: 300,
            lastHoldDeclarationAt: now.addingTimeInterval(-200),
            hidIdleAtLastDeclaration: 165,
            now: now
        )
        try expect(delayNeg == nil, "negative displaySleepSeconds must return nil (no scheduled check)")
    }

    static func testEngineRefreshStatusSnapshotAndLifecycle() throws {
        var cfg = PerceptorConfig()
        cfg.paused = true
        let engine = PerceptorEngine(config: cfg, visionRunner: VisionRunner(helperPath: "/nonexistent/helper"))
        engine.start()
        let snap = engine.refreshStatusSnapshot()
        try expectEqual(snap.state, .paused)
        try expect(snap.nextCheckInSeconds == nil, "paused engine must not schedule checks")
        engine.stop()
    }

    // MARK: - 3D AC RMS Math

    static func testCompute3DACRMS() throws {
        // Constant gravity vector -> 0 AC RMS
        let constant = Array(repeating: (0.0, 0.0, -1.0), count: 50)
        let resConst = HardwareProbe.compute3DACRMS(samples: constant)
        try expectEqual(resConst.sampleCount, 50)
        try expectApprox(resConst.rmsG, 0.0, accuracy: 1e-9)

        // Alternating +/- 0.01g along X -> RMS = 0.01g
        let alternating = (0..<100).map { i in (i % 2 == 0 ? 0.01 : -0.01, 0.0, -1.0) }
        let resAlt = HardwareProbe.compute3DACRMS(samples: alternating)
        try expectEqual(resAlt.sampleCount, 100)
        try expectApprox(resAlt.rmsG, 0.01, accuracy: 1e-9)
    }

    // MARK: - Vision JSON Round-Trip

    static func testVisionResponsesJSONRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let check = VisionCheckResponse(
            attending: true,
            signal: .vision,
            error: nil,
            metrics: VisionMetrics(
                cameraName: "Logitech Webcam C925e",
                cameraOnMs: 440.5,
                visionMs: 8.2,
                meanY: 112.4,
                facesDetected: 1,
                confidence: 0.98,
                faceHeight: 0.28,
                yawDeg: -4.2,
                pitchDeg: 6.1,
                rollDeg: 1.0,
                avgEAR: 0.29,
                avgPupilY: 0.52,
                noseMouthRatio: 0.44,
                ownerL2Distance: 0.23,
                reasons: []
            )
        )
        let checkData = try encoder.encode(check)
        let checkDecoded = try decoder.decode(VisionCheckResponse.self, from: checkData)
        try expectEqual(checkDecoded, check)

        let enroll = VisionEnrollResponse(
            success: true,
            sampleCount: 5,
            cameraName: "Logitech Webcam C925e",
            error: nil
        )
        let enrollData = try encoder.encode(enroll)
        let enrollDecoded = try decoder.decode(VisionEnrollResponse.self, from: enrollData)
        try expectEqual(enrollDecoded, enroll)

        let cam = PhysicalCameraInfo(
            id: "usb-c925e",
            name: "Logitech Webcam C925e",
            transport: "usb ",
            isBuiltIn: false,
            isSuspended: false,
            isInUse: false
        )
        let cameras = VisionCamerasResponse(
            clamshell: true,
            builtInDisplayOnline: false,
            authorizationStatus: 3,
            selectedCamera: cam,
            allPhysicalCameras: [cam]
        )
        let camerasData = try encoder.encode(cameras)
        let camerasDecoded = try decoder.decode(VisionCamerasResponse.self, from: camerasData)
        try expectEqual(camerasDecoded, cameras)

        let perm = VisionPermissionResponse(authorized: true, status: 3)
        let permData = try encoder.encode(perm)
        let permDecoded = try decoder.decode(VisionPermissionResponse.self, from: permData)
        try expectEqual(permDecoded, perm)
    }
}
