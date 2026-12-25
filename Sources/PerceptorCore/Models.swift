import Foundation

public enum CheckSignal: String, Codable, Sendable {
    case trackpad
    case imu
    case vision
    case audio
    case manualOverride
    case idle
    case externalAssertion
    case locked
    case displayAsleep
    case noCameraClamshell
    case cameraPermissionDenied
    case ownerNotEnrolled
    case cameraInUse
    case paused
    case neverSleep
    case error
}

public struct PhysicalCameraInfo: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var transport: String
    public var isBuiltIn: Bool
    public var isSuspended: Bool
    public var isInUse: Bool

    public init(
        id: String,
        name: String,
        transport: String,
        isBuiltIn: Bool,
        isSuspended: Bool,
        isInUse: Bool
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.isBuiltIn = isBuiltIn
        self.isSuspended = isSuspended
        self.isInUse = isInUse
    }
}

public struct VisionMetrics: Codable, Equatable, Sendable {
    public var cameraName: String?
    public var cameraOnMs: Double
    public var visionMs: Double
    public var meanY: Double
    public var facesDetected: Int
    public var confidence: Float?
    public var faceHeight: Double?
    public var yawDeg: Double?
    public var pitchDeg: Double?
    public var rollDeg: Double?
    public var avgEAR: Double?
    public var avgPupilY: Double?
    public var noseMouthRatio: Double?
    public var ownerL2Distance: Float?
    public var reasons: [String]

    public init(
        cameraName: String? = nil,
        cameraOnMs: Double = 0,
        visionMs: Double = 0,
        meanY: Double = 0,
        facesDetected: Int = 0,
        confidence: Float? = nil,
        faceHeight: Double? = nil,
        yawDeg: Double? = nil,
        pitchDeg: Double? = nil,
        rollDeg: Double? = nil,
        avgEAR: Double? = nil,
        avgPupilY: Double? = nil,
        noseMouthRatio: Double? = nil,
        ownerL2Distance: Float? = nil,
        reasons: [String] = []
    ) {
        self.cameraName = cameraName
        self.cameraOnMs = cameraOnMs
        self.visionMs = visionMs
        self.meanY = meanY
        self.facesDetected = facesDetected
        self.confidence = confidence
        self.faceHeight = faceHeight
        self.yawDeg = yawDeg
        self.pitchDeg = pitchDeg
        self.rollDeg = rollDeg
        self.avgEAR = avgEAR
        self.avgPupilY = avgPupilY
        self.noseMouthRatio = noseMouthRatio
        self.ownerL2Distance = ownerL2Distance
        self.reasons = reasons
    }
}

public struct VisionCheckResponse: Codable, Equatable, Sendable {
    public var attending: Bool
    public var signal: CheckSignal
    public var error: String?
    public var metrics: VisionMetrics?

    public init(
        attending: Bool,
        signal: CheckSignal,
        error: String? = nil,
        metrics: VisionMetrics? = nil
    ) {
        self.attending = attending
        self.signal = signal
        self.error = error
        self.metrics = metrics
    }
}

public struct VisionEnrollResponse: Codable, Equatable, Sendable {
    public var success: Bool
    public var sampleCount: Int
    public var cameraName: String?
    public var error: String?

    public init(
        success: Bool,
        sampleCount: Int,
        cameraName: String? = nil,
        error: String? = nil
    ) {
        self.success = success
        self.sampleCount = sampleCount
        self.cameraName = cameraName
        self.error = error
    }
}

public struct VisionCamerasResponse: Codable, Equatable, Sendable {
    public var clamshell: Bool
    public var builtInDisplayOnline: Bool
    public var authorizationStatus: Int
    public var selectedCamera: PhysicalCameraInfo?
    public var allPhysicalCameras: [PhysicalCameraInfo]

    public init(
        clamshell: Bool,
        builtInDisplayOnline: Bool,
        authorizationStatus: Int,
        selectedCamera: PhysicalCameraInfo? = nil,
        allPhysicalCameras: [PhysicalCameraInfo] = []
    ) {
        self.clamshell = clamshell
        self.builtInDisplayOnline = builtInDisplayOnline
        self.authorizationStatus = authorizationStatus
        self.selectedCamera = selectedCamera
        self.allPhysicalCameras = allPhysicalCameras
    }
}

public struct VisionPermissionResponse: Codable, Equatable, Sendable {
    public let authorized: Bool
    public let status: Int

    public init(authorized: Bool, status: Int) {
        self.authorized = authorized
        self.status = status
    }
}

public struct OwnerProfile: Codable, Equatable, Sendable {
    public var version: Int
    public var enrolledAt: Date
    public var templates: [[Float]]

    public init(
        version: Int = 1,
        enrolledAt: Date = Date(),
        templates: [[Float]]
    ) {
        self.version = version
        self.enrolledAt = enrolledAt
        self.templates = templates
    }

    public static func l2Distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else {
            return .infinity
        }
        var sumSq: Double = 0.0
        for i in 0..<a.count {
            let d = Double(a[i]) - Double(b[i])
            sumSq += d * d
        }
        return Float(sumSq.squareRoot())
    }

    public func minL2Distance(to embedding: [Float]) -> Float? {
        guard !templates.isEmpty, !embedding.isEmpty else {
            return nil
        }
        var best: Float?
        for template in templates {
            let dist = Self.l2Distance(template, embedding)
            if dist.isFinite {
                if let currentBest = best {
                    if dist < currentBest {
                        best = dist
                    }
                } else {
                    best = dist
                }
            }
        }
        return best
    }
}

public enum EngineState: String, Codable, Sendable {
    case monitoring
    case holdingAwake
    case paused
    case dormantNeverSleep
    case noCameraClamshell
    case needsPermission
    case needsEnrollment
}

public enum HardwareMode: String, Codable, Sendable {
    case laptop
    case clamshell
}

public struct EngineStatus: Codable, Equatable, Sendable {
    public var state: EngineState
    public var mode: HardwareMode
    public var lastSignal: CheckSignal
    public var lastCheckAt: Date?
    public var lastCheckDetail: String
    public var nextCheckInSeconds: Double?
    public var displaySleepSeconds: Double
    public var hidIdleSeconds: Double
    public var powerSource: String
    public var ownerEnrolled: Bool
    public var ownerOnlyEnabled: Bool
    public var paused: Bool
    public var manualKeepAwake: Bool
    public var cameraFallbackEnabled: Bool
    public var activeCameraName: String?

    public init(
        state: EngineState,
        mode: HardwareMode,
        lastSignal: CheckSignal,
        lastCheckAt: Date?,
        lastCheckDetail: String,
        nextCheckInSeconds: Double?,
        displaySleepSeconds: Double,
        hidIdleSeconds: Double,
        powerSource: String,
        ownerEnrolled: Bool,
        ownerOnlyEnabled: Bool,
        paused: Bool,
        manualKeepAwake: Bool,
        cameraFallbackEnabled: Bool,
        activeCameraName: String?
    ) {
        self.state = state
        self.mode = mode
        self.lastSignal = lastSignal
        self.lastCheckAt = lastCheckAt
        self.lastCheckDetail = lastCheckDetail
        self.nextCheckInSeconds = nextCheckInSeconds
        self.displaySleepSeconds = displaySleepSeconds
        self.hidIdleSeconds = hidIdleSeconds
        self.powerSource = powerSource
        self.ownerEnrolled = ownerEnrolled
        self.ownerOnlyEnabled = ownerOnlyEnabled
        self.paused = paused
        self.manualKeepAwake = manualKeepAwake
        self.cameraFallbackEnabled = cameraFallbackEnabled
        self.activeCameraName = activeCameraName
    }
}
