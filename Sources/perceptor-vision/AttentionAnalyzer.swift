import CoreGraphics
import CoreVideo
import Foundation
import PerceptorCore
import Vision

struct EnrollmentSampleResult {
    let accepted: Bool
    let vector: [Float]?
    let reasons: [String]
}

enum AttentionAnalyzer {
    private struct EyeMetrics {
        let ear: Double
        let pupilY: Double?
        let center: CGPoint
    }

    private struct RawFaceAnalysis {
        let visionMs: Double
        let facesDetected: Int
        let primaryFace: VNFaceObservation?
        let confidence: Float?
        let faceHeight: Double?
        let yawDeg: Double?
        let pitchDeg: Double?
        let rollDeg: Double?
        let avgEAR: Double?
        let avgPupilY: Double?
        let noseMouthRatio: Double?
        let featureVector: [Float]?
    }

    /// Computes a tight padded face ROI clamped to normalized image coordinates [0, 1].
    /// Used identically for both enrollment and owner verification so L2 distances align 1:1.
    static func paddedFaceROI(for boundingBox: CGRect, padFraction: CGFloat = 0.05) -> CGRect {
        let padX = boundingBox.width * padFraction
        let padY = boundingBox.height * padFraction
        let minX = max(0.0, boundingBox.minX - padX)
        let minY = max(0.0, boundingBox.minY - padY)
        let maxX = min(1.0, boundingBox.maxX + padX)
        let maxY = min(1.0, boundingBox.maxY + padY)
        let width = max(0.01, maxX - minX)
        let height = max(0.01, maxY - minY)
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    private static func computeEyeMetrics(
        eye: VNFaceLandmarkRegion2D?,
        pupil: VNFaceLandmarkRegion2D?
    ) -> EyeMetrics? {
        guard let points = eye?.normalizedPoints, points.count >= 4 else { return nil }
        let xs = points.map { Double($0.x) }
        let ys = points.map { Double($0.y) }
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max() else {
            return nil
        }

        let width = maxX - minX
        let height = maxY - minY
        guard width > 1e-5 else { return nil }

        let ear = height / width
        let centerX = xs.reduce(0, +) / Double(xs.count)
        let centerY = ys.reduce(0, +) / Double(ys.count)

        var pupilY: Double?
        if let pupilPoints = pupil?.normalizedPoints, !pupilPoints.isEmpty, height > 1e-5 {
            let py = pupilPoints.map { Double($0.y) }.reduce(0, +) / Double(pupilPoints.count)
            pupilY = (py - minY) / height
        }

        return EyeMetrics(ear: ear, pupilY: pupilY, center: CGPoint(x: centerX, y: centerY))
    }

    private static func regionCentroid(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
        guard let points = region?.normalizedPoints, !points.isEmpty else { return nil }
        let cx = points.map { Double($0.x) }.reduce(0, +) / Double(points.count)
        let cy = points.map { Double($0.y) }.reduce(0, +) / Double(points.count)
        return CGPoint(x: cx, y: cy)
    }

    private static func extractFeatureVector(from observation: VNFeaturePrintObservation) -> [Float] {
        let count = observation.elementCount
        guard count > 0 else { return [] }
        var vector = [Float](repeating: 0, count: count)
        observation.data.withUnsafeBytes { rawBuffer in
            let floats = rawBuffer.bindMemory(to: Float.self)
            let n = min(count, floats.count)
            for idx in 0..<n {
                vector[idx] = floats[idx]
            }
        }
        return vector
    }

    private static func selectPrimaryFace(
        from observations: [VNFaceObservation],
        minConfidence: Float
    ) -> VNFaceObservation? {
        guard !observations.isEmpty else { return nil }
        let confident = observations.filter { $0.confidence >= minConfidence }
        let pool = confident.isEmpty ? observations : confident
        return pool.max { lhs, rhs in
            let lhsArea = lhs.boundingBox.width * lhs.boundingBox.height
            let rhsArea = rhs.boundingBox.width * rhs.boundingBox.height
            if lhsArea != rhsArea {
                return lhsArea < rhsArea
            }
            return lhs.confidence < rhs.confidence
        }
    }

    private static func runVisionRequests(
        on pixelBuffer: CVPixelBuffer,
        minConfidence: Float,
        extractFeaturePrint: Bool
    ) throws -> RawFaceAnalysis {
        let startMs = MonotonicClock.nowMs()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])

        let faceRectRequest = VNDetectFaceRectanglesRequest()
        faceRectRequest.revision = VNDetectFaceRectanglesRequestRevision3
        try handler.perform([faceRectRequest])

        let faces = faceRectRequest.results ?? []
        guard let primary = selectPrimaryFace(from: faces, minConfidence: minConfidence) else {
            return RawFaceAnalysis(
                visionMs: MonotonicClock.nowMs() - startMs,
                facesDetected: faces.count,
                primaryFace: nil,
                confidence: nil,
                faceHeight: nil,
                yawDeg: nil,
                pitchDeg: nil,
                rollDeg: nil,
                avgEAR: nil,
                avgPupilY: nil,
                noseMouthRatio: nil,
                featureVector: nil
            )
        }

        let landmarksRequest = VNDetectFaceLandmarksRequest()
        landmarksRequest.revision = VNDetectFaceLandmarksRequestRevision3
        landmarksRequest.inputFaceObservations = [primary]

        var secondStageRequests: [VNRequest] = [landmarksRequest]
        var featurePrintRequest: VNGenerateImageFeaturePrintRequest?
        if extractFeaturePrint {
            let fpReq = VNGenerateImageFeaturePrintRequest()
            fpReq.revision = VNGenerateImageFeaturePrintRequestRevision2
            fpReq.regionOfInterest = paddedFaceROI(for: primary.boundingBox)
            featurePrintRequest = fpReq
            secondStageRequests.append(fpReq)
        }

        try handler.perform(secondStageRequests)

        let landmarks = landmarksRequest.results?.first?.landmarks
        let leftEye = computeEyeMetrics(eye: landmarks?.leftEye, pupil: landmarks?.leftPupil)
        let rightEye = computeEyeMetrics(eye: landmarks?.rightEye, pupil: landmarks?.rightPupil)
        let noseCenter = regionCentroid(landmarks?.nose)
        let mouthCenter = regionCentroid(landmarks?.outerLips) ?? regionCentroid(landmarks?.innerLips)

        let avgEAR: Double? = {
            switch (leftEye?.ear, rightEye?.ear) {
            case let (l?, r?): return (l + r) / 2.0
            case let (l?, nil): return l
            case let (nil, r?): return r
            default: return nil
            }
        }()

        let avgPupilY: Double? = {
            switch (leftEye?.pupilY, rightEye?.pupilY) {
            case let (l?, r?): return (l + r) / 2.0
            case let (l?, nil): return l
            case let (nil, r?): return r
            default: return nil
            }
        }()

        var noseMouthRatio: Double?
        if let le = leftEye, let re = rightEye, let nose = noseCenter, let mouth = mouthCenter {
            let eyeMidY = (Double(le.center.y) + Double(re.center.y)) / 2.0
            let eyeToMouth = eyeMidY - Double(mouth.y)
            if eyeToMouth > 1e-4 {
                noseMouthRatio = (eyeMidY - Double(nose.y)) / eyeToMouth
            }
        }

        let yawDeg = primary.yaw.map { $0.doubleValue * 180.0 / .pi }
        let pitchDeg = primary.pitch.map { $0.doubleValue * 180.0 / .pi }
        let rollDeg = primary.roll.map { $0.doubleValue * 180.0 / .pi }
        let featureVector = featurePrintRequest?.results?.first.map { extractFeatureVector(from: $0) }

        return RawFaceAnalysis(
            visionMs: MonotonicClock.nowMs() - startMs,
            facesDetected: faces.count,
            primaryFace: primary,
            confidence: primary.confidence,
            faceHeight: Double(primary.boundingBox.height),
            yawDeg: yawDeg,
            pitchDeg: pitchDeg,
            rollDeg: rollDeg,
            avgEAR: avgEAR,
            avgPupilY: avgPupilY,
            noseMouthRatio: noseMouthRatio,
            featureVector: featureVector
        )
    }

    private static func evaluateAttentionGates(
        raw: RawFaceAnalysis,
        config: PerceptorConfig
    ) -> (passed: Bool, reasons: [String]) {
        guard raw.facesDetected >= 1, raw.primaryFace != nil else {
            return (false, ["no_face_detected"])
        }

        var failures: [String] = []

        if let conf = raw.confidence {
            if conf < config.minFaceConfidence {
                failures.append(String(format: "confidence %.2f < %.2f", conf, config.minFaceConfidence))
            }
        } else {
            failures.append("missing_confidence")
        }

        if let height = raw.faceHeight {
            if height < config.minFaceHeight {
                failures.append(String(format: "faceHeight %.2f < %.2f", height, config.minFaceHeight))
            }
        } else {
            failures.append("missing_face_height")
        }

        if let yaw = raw.yawDeg, !yaw.isNaN {
            if abs(yaw) > config.maxYawDegrees {
                failures.append(String(format: "|yaw| %.1f > %.1f", abs(yaw), config.maxYawDegrees))
            }
        } else {
            failures.append("missing_yaw")
        }

        if let pitch = raw.pitchDeg, !pitch.isNaN {
            if abs(pitch) > config.maxPitchDegrees {
                failures.append(String(format: "|pitch| %.1f > %.1f", abs(pitch), config.maxPitchDegrees))
            }
        } else {
            failures.append("missing_pitch")
        }

        if let ear = raw.avgEAR, ear < config.minEAR {
            failures.append(String(format: "avgEAR %.2f < %.2f", ear, config.minEAR))
        }

        if let pupilY = raw.avgPupilY, pupilY < config.minPupilY {
            failures.append(String(format: "avgPupilY %.2f < %.2f", pupilY, config.minPupilY))
        }

        if let nmRatio = raw.noseMouthRatio, nmRatio > config.maxNoseMouthRatio {
            failures.append(String(format: "noseMouthRatio %.2f > %.2f", nmRatio, config.maxNoseMouthRatio))
        }

        return (failures.isEmpty, failures)
    }

    /// Runs full Vision attention analysis (+ optional Keychain owner FeaturePrint verification).
    /// Always zeroes the CVPixelBuffer in RAM before returning.
    static func analyzeCheck(
        frame: CapturedFrame,
        cameraName: String,
        config: PerceptorConfig,
        ownerProfile: OwnerProfile? = nil
    ) -> VisionCheckResponse {
        defer { PixelBufferMemory.zeroPixelBuffer(frame.pixelBuffer) }

        let resolvedProfile: OwnerProfile?
        if config.ownerOnly {
            resolvedProfile = ownerProfile ?? KeychainStore.loadOwnerProfile()
            if resolvedProfile == nil || (resolvedProfile?.templates.isEmpty ?? true) {
                let metrics = VisionMetrics(
                    cameraName: cameraName,
                    cameraOnMs: frame.cameraOnMs,
                    visionMs: 0.0,
                    meanY: frame.meanY,
                    facesDetected: 0,
                    confidence: nil,
                    faceHeight: nil,
                    yawDeg: nil,
                    pitchDeg: nil,
                    rollDeg: nil,
                    avgEAR: nil,
                    avgPupilY: nil,
                    noseMouthRatio: nil,
                    ownerL2Distance: nil,
                    reasons: ["owner_not_enrolled"]
                )
                return VisionCheckResponse(
                    attending: false,
                    signal: .ownerNotEnrolled,
                    error: "Owner-only mode is enabled, but no owner profile is enrolled.",
                    metrics: metrics
                )
            }
        } else {
            resolvedProfile = nil
        }

        do {
            let raw = try runVisionRequests(
                on: frame.pixelBuffer,
                minConfidence: config.minFaceConfidence,
                extractFeaturePrint: config.ownerOnly
            )

            var (attending, reasons) = evaluateAttentionGates(raw: raw, config: config)
            var ownerDistance: Float?

            if config.ownerOnly, let profile = resolvedProfile {
                if let vector = raw.featureVector, !vector.isEmpty {
                    if let dist = profile.minL2Distance(to: vector) {
                        ownerDistance = dist
                        if dist > config.ownerL2Threshold {
                            attending = false
                            reasons.append(String(format: "ownerL2 %.3f > %.2f", dist, config.ownerL2Threshold))
                        }
                    } else {
                        attending = false
                        reasons.append("owner_distance_unavailable")
                    }
                } else if raw.facesDetected >= 1 {
                    attending = false
                    reasons.append("feature_print_unavailable")
                }
            }

            if attending && reasons.isEmpty {
                reasons = ["attending"]
            }

            let metrics = VisionMetrics(
                cameraName: cameraName,
                cameraOnMs: frame.cameraOnMs,
                visionMs: raw.visionMs,
                meanY: frame.meanY,
                facesDetected: raw.facesDetected,
                confidence: raw.confidence,
                faceHeight: raw.faceHeight,
                yawDeg: raw.yawDeg,
                pitchDeg: raw.pitchDeg,
                rollDeg: raw.rollDeg,
                avgEAR: raw.avgEAR,
                avgPupilY: raw.avgPupilY,
                noseMouthRatio: raw.noseMouthRatio,
                ownerL2Distance: ownerDistance,
                reasons: reasons
            )

            return VisionCheckResponse(
                attending: attending,
                signal: .vision,
                error: nil,
                metrics: metrics
            )
        } catch {
            return VisionCheckResponse(
                attending: false,
                signal: .error,
                error: "Vision analysis failed: \(error.localizedDescription)",
                metrics: nil
            )
        }
    }

    /// Validates that a single enrollment frame shows a clear face looking at the screen
    /// and extracts its 768-dim FeaturePrint vector. Always zeroes the pixel buffer in RAM.
    static func extractEnrollmentSample(
        frame: CapturedFrame,
        config: PerceptorConfig
    ) -> EnrollmentSampleResult {
        defer { PixelBufferMemory.zeroPixelBuffer(frame.pixelBuffer) }

        do {
            let raw = try runVisionRequests(
                on: frame.pixelBuffer,
                minConfidence: config.minFaceConfidence,
                extractFeaturePrint: true
            )
            let (passed, reasons) = evaluateAttentionGates(raw: raw, config: config)
            guard passed, let vector = raw.featureVector, !vector.isEmpty else {
                var allReasons = reasons
                if raw.featureVector == nil || (raw.featureVector?.isEmpty ?? true) {
                    allReasons.append("feature_print_unavailable")
                }
                return EnrollmentSampleResult(accepted: false, vector: nil, reasons: allReasons)
            }
            return EnrollmentSampleResult(accepted: true, vector: vector, reasons: [])
        } catch {
            return EnrollmentSampleResult(
                accepted: false,
                vector: nil,
                reasons: ["vision_error: \(error.localizedDescription)"]
            )
        }
    }
}
