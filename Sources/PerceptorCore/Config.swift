import Foundation

public struct PerceptorConfig: Codable, Equatable, Sendable {
    public var ownerOnly: Bool = true
    public var cameraFallbackEnabled: Bool = true
    public var paused: Bool = false
    public var manualKeepAwake: Bool = false
    public var keepAwakeWhileAudioPlaying: Bool = false
    public var autoUpdateEnabled: Bool = false
    public var leadTimeSeconds: Double = 15.0
    public var maxYawDegrees: Double = 30.0
    public var maxPitchDegrees: Double = 25.0
    public var minEAR: Double = 0.16
    public var minPupilY: Double = 0.25
    public var maxNoseMouthRatio: Double = 0.65
    public var minFaceHeight: Double = 0.10
    public var minFaceConfidence: Float = 0.50
    public var ownerL2Threshold: Float = 0.55
    public var imuBurstSeconds: Double = 1.5
    public var imuMotionThresholdG: Double = 0.004

    public init(
        ownerOnly: Bool = true,
        cameraFallbackEnabled: Bool = true,
        paused: Bool = false,
        manualKeepAwake: Bool = false,
        keepAwakeWhileAudioPlaying: Bool = false,
        autoUpdateEnabled: Bool = false,
        leadTimeSeconds: Double = 15.0,
        maxYawDegrees: Double = 30.0,
        maxPitchDegrees: Double = 25.0,
        minEAR: Double = 0.16,
        minPupilY: Double = 0.25,
        maxNoseMouthRatio: Double = 0.65,
        minFaceHeight: Double = 0.10,
        minFaceConfidence: Float = 0.50,
        ownerL2Threshold: Float = 0.55,
        imuBurstSeconds: Double = 1.5,
        imuMotionThresholdG: Double = 0.004
    ) {
        self.ownerOnly = ownerOnly
        self.cameraFallbackEnabled = cameraFallbackEnabled
        self.paused = paused
        self.manualKeepAwake = manualKeepAwake
        self.keepAwakeWhileAudioPlaying = keepAwakeWhileAudioPlaying
        self.autoUpdateEnabled = autoUpdateEnabled
        self.leadTimeSeconds = leadTimeSeconds
        self.maxYawDegrees = maxYawDegrees
        self.maxPitchDegrees = maxPitchDegrees
        self.minEAR = minEAR
        self.minPupilY = minPupilY
        self.maxNoseMouthRatio = maxNoseMouthRatio
        self.minFaceHeight = minFaceHeight
        self.minFaceConfidence = minFaceConfidence
        self.ownerL2Threshold = ownerL2Threshold
        self.imuBurstSeconds = imuBurstSeconds
        self.imuMotionThresholdG = imuMotionThresholdG
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PerceptorConfig()
        self.ownerOnly = try container.decodeIfPresent(Bool.self, forKey: .ownerOnly) ?? defaults.ownerOnly
        self.cameraFallbackEnabled = try container.decodeIfPresent(Bool.self, forKey: .cameraFallbackEnabled) ?? defaults.cameraFallbackEnabled
        self.paused = try container.decodeIfPresent(Bool.self, forKey: .paused) ?? defaults.paused
        self.manualKeepAwake = try container.decodeIfPresent(Bool.self, forKey: .manualKeepAwake) ?? defaults.manualKeepAwake
        self.keepAwakeWhileAudioPlaying = try container.decodeIfPresent(Bool.self, forKey: .keepAwakeWhileAudioPlaying) ?? defaults.keepAwakeWhileAudioPlaying
        self.autoUpdateEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateEnabled) ?? defaults.autoUpdateEnabled
        self.leadTimeSeconds = try container.decodeIfPresent(Double.self, forKey: .leadTimeSeconds) ?? defaults.leadTimeSeconds
        self.maxYawDegrees = try container.decodeIfPresent(Double.self, forKey: .maxYawDegrees) ?? defaults.maxYawDegrees
        self.maxPitchDegrees = try container.decodeIfPresent(Double.self, forKey: .maxPitchDegrees) ?? defaults.maxPitchDegrees
        self.minEAR = try container.decodeIfPresent(Double.self, forKey: .minEAR) ?? defaults.minEAR
        self.minPupilY = try container.decodeIfPresent(Double.self, forKey: .minPupilY) ?? defaults.minPupilY
        self.maxNoseMouthRatio = try container.decodeIfPresent(Double.self, forKey: .maxNoseMouthRatio) ?? defaults.maxNoseMouthRatio
        self.minFaceHeight = try container.decodeIfPresent(Double.self, forKey: .minFaceHeight) ?? defaults.minFaceHeight
        self.minFaceConfidence = try container.decodeIfPresent(Float.self, forKey: .minFaceConfidence) ?? defaults.minFaceConfidence
        self.ownerL2Threshold = try container.decodeIfPresent(Float.self, forKey: .ownerL2Threshold) ?? defaults.ownerL2Threshold
        self.imuBurstSeconds = try container.decodeIfPresent(Double.self, forKey: .imuBurstSeconds) ?? defaults.imuBurstSeconds
        self.imuMotionThresholdG = try container.decodeIfPresent(Double.self, forKey: .imuMotionThresholdG) ?? defaults.imuMotionThresholdG
    }

    public static let defaultConfigURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Perceptor", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }()

    public static func load(from url: URL = defaultConfigURL) -> PerceptorConfig {
        guard let data = try? Data(contentsOf: url) else {
            return PerceptorConfig()
        }
        let decoder = JSONDecoder()
        return (try? decoder.decode(PerceptorConfig.self, from: data)) ?? PerceptorConfig()
    }

    public func save(to url: URL = defaultConfigURL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}
