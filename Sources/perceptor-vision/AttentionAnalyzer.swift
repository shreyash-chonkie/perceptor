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

    private struct GateEvaluation {
        let passed: Bool
        let failedOnlyEAR: Bool
        let reasons: [String]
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

    private static func runFeaturePrintOnly(
        on pixelBuffer: CVPixelBuffer,
        faceBoundingBox: CGRect
    ) throws -> (vector: [Float]?, visionMs: Double) {
        let startMs = MonotonicClock.nowMs()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        let fpReq = VNGenerateImageFeaturePrintRequest()
        fpReq.revision = VNGenerateImageFeaturePrintRequestRevision2
        fpReq.regionOfInterest = paddedFaceROI(for: faceBoundingBox)
        try handler.perform([fpReq])
        let vector = fpReq.results?.first.map { extractFeatureVector(from: $0) }
        return (vector, MonotonicClock.nowMs() - startMs)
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
    ) -> GateEvaluation {
        guard raw.facesDetected >= 1, raw.primaryFace != nil else {
            return GateEvaluation(passed: false, failedOnlyEAR: false, reasons: ["no_face_detected"])
        }

        var otherFailures: [String] = []
        var earFailure: String?

        if let conf = raw.confidence {
            if conf < config.minFaceConfidence {
                otherFailures.append(String(format: "confidence %.2f < %.2f", conf, config.minFaceConfidence))
            }
        } else {
            otherFailures.append("missing_confidence")
        }

        if let height = raw.faceHeight {
            if height < config.minFaceHeight {
                otherFailures.append(String(format: "faceHeight %.2f < %.2f", height, config.minFaceHeight))
            }
        } else {
            otherFailures.append("missing_face_height")
        }

        if let yaw = raw.yawDeg, !yaw.isNaN {
            if abs(yaw) > config.maxYawDegrees {
                otherFailures.append(String(format: "|yaw| %.1f > %.1f", abs(yaw), config.maxYawDegrees))
            }
        } else {
            otherFailures.append("missing_yaw")
        }

        if let pitch = raw.pitchDeg, !pitch.isNaN {
            if abs(pitch) > config.maxPitchDegrees {
                otherFailures.append(String(format: "|pitch| %.1f > %.1f", abs(pitch), config.maxPitchDegrees))
            }
        } else {
            otherFailures.append("missing_pitch")
        }

        if let ear = raw.avgEAR, ear < config.minEAR {
            earFailure = String(format: "avgEAR %.2f < %.2f", ear, config.minEAR)
        }

        if let pupilY = raw.avgPupilY, pupilY < config.minPupilY {
            otherFailures.append(String(format: "avgPupilY %.2f < %.2f", pupilY, config.minPupilY))
        }

        if let nmRatio = raw.noseMouthRatio, nmRatio > config.maxNoseMouthRatio {
            otherFailures.append(String(format: "noseMouthRatio %.2f > %.2f", nmRatio, config.maxNoseMouthRatio))
        }

        let allFailures = otherFailures + (earFailure.map { [$0] } ?? [])
        let failedOnlyEAR = (earFailure != nil) && otherFailures.isEmpty
        return GateEvaluation(
            passed: allFailures.isEmpty,
            failedOnlyEAR: failedOnlyEAR,
            reasons: allFailures
        )
    }

    private static func buildCheckResponse(
        raw: RawFaceAnalysis,
        gate: GateEvaluation,
        featureVector: [Float]?,
        totalVisionMs: Double,
        cameraOnMs: Double,
        meanY: Double,
        cameraName: String,
        config: PerceptorConfig,
        ownerProfile: OwnerProfile?,
        extraReasons: [String] = []
    ) -> VisionCheckResponse {
        var attending = gate.passed
        var reasons = gate.reasons
        var ownerDistance: Float?

        if config.ownerOnly, let profile = ownerProfile {
            if let vector = featureVector, !vector.isEmpty {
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
            } else if attending {
                attending = false
                reasons.append("feature_print_unavailable")
            }
        }

        if attending && reasons.isEmpty {
            reasons = ["attending"]
        }
        if !extraReasons.isEmpty {
            reasons.append(contentsOf: extraReasons)
        }

        let metrics = VisionMetrics(
            cameraName: cameraName,
            cameraOnMs: cameraOnMs,
            visionMs: totalVisionMs,
            meanY: meanY,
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
    }

    private static func resolveOwnerProfile(
        config: PerceptorConfig,
        override: OwnerProfile?,
        cameraName: String,
        cameraOnMs: Double,
        meanY: Double
    ) -> (profile: OwnerProfile?, missingResponse: VisionCheckResponse?) {
        guard config.ownerOnly else { return (nil, nil) }
        let resolved = override ?? KeychainStore.loadOwnerProfile()
        if resolved == nil || (resolved?.templates.isEmpty ?? true) {
            let metrics = VisionMetrics(
                cameraName: cameraName,
                cameraOnMs: cameraOnMs,
                visionMs: 0.0,
                meanY: meanY,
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
            return (
                nil,
                VisionCheckResponse(
                    attending: false,
                    signal: .ownerNotEnrolled,
                    error: "Owner-only mode is enabled, but no owner profile is enrolled.",
                    metrics: metrics
                )
            )
        }
        return (resolved, nil)
    }

    /// Runs full Vision attention analysis on a single already-captured frame (+ optional Keychain owner check).
    /// Always zeroes the CVPixelBuffer in RAM before returning.
    static func analyzeCheck(
        frame: CapturedFrame,
        cameraName: String,
        config: PerceptorConfig,
        ownerProfile: OwnerProfile? = nil
    ) -> VisionCheckResponse {
        defer { PixelBufferMemory.zeroPixelBuffer(frame.pixelBuffer) }

        let (resolvedProfile, missing) = resolveOwnerProfile(
            config: config,
            override: ownerProfile,
            cameraName: cameraName,
            cameraOnMs: frame.cameraOnMs,
            meanY: frame.meanY
        )
        if let missing { return missing }

        do {
            let raw = try runVisionRequests(
                on: frame.pixelBuffer,
                minConfidence: config.minFaceConfidence,
                extractFeaturePrint: config.ownerOnly
            )
            let gate = evaluateAttentionGates(raw: raw, config: config)
            return buildCheckResponse(
                raw: raw,
                gate: gate,
                featureVector: raw.featureVector,
                totalVisionMs: raw.visionMs,
                cameraOnMs: frame.cameraOnMs,
                meanY: frame.meanY,
                cameraName: cameraName,
                config: config,
                ownerProfile: resolvedProfile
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

    /// Blink-safe attention check over a live capture session:
    /// - Normal open-eye / away / no-face checks take 1 single frame and stop the camera immediately.
    /// - If Frame #1 fails attention gates SOLELY because `avgEAR < config.minEAR` (possible ~150 ms blink),
    ///   zeroes Frame #1 immediately, grabs one follow-up frame ~300 ms later from the same session,
    ///   stops the camera immediately, and re-evaluates on Frame #2 (confirming blink vs genuinely closed eyes).
    /// - Always zeroes every CVPixelBuffer in RAM.
    static func analyzeBlinkSafeCheck(
        session: LiveCaptureSession,
        cameraName: String,
        config: PerceptorConfig,
        ownerProfile: OwnerProfile? = nil,
        blinkRetryDelayMs: Double = 300.0
    ) -> VisionCheckResponse {
        defer { _ = session.stop() }

        do {
            let firstFrame = try session.startAndGrabInitialFrame()
            return analyzeBlinkSafeFrames(
                firstFrame: firstFrame,
                fetchSecondFrame: {
                    try session.grabFollowUpFrame(after: firstFrame.capturedAtMs, delayMs: blinkRetryDelayMs)
                },
                stopCamera: {
                    session.stop()
                },
                cameraName: cameraName,
                config: config,
                ownerProfile: ownerProfile
            )
        } catch {
            return VisionCheckResponse(
                attending: false,
                signal: .error,
                error: error.localizedDescription,
                metrics: nil
            )
        }
    }

    /// Core blink-safe two-stage evaluator (separated from AVCaptureSession for deterministic testing).
    /// Owns and zeroes `firstFrame.pixelBuffer` and any fetched second frame buffer before returning.
    static func analyzeBlinkSafeFrames(
        firstFrame: CapturedFrame,
        fetchSecondFrame: () throws -> CapturedFrame,
        stopCamera: () -> Double,
        cameraName: String,
        config: PerceptorConfig,
        ownerProfile: OwnerProfile? = nil
    ) -> VisionCheckResponse {
        var firstFrameZeroed = false
        func zeroFirstIfNeeded() {
            if !firstFrameZeroed {
                PixelBufferMemory.zeroPixelBuffer(firstFrame.pixelBuffer)
                firstFrameZeroed = true
            }
        }
        defer {
            zeroFirstIfNeeded()
            _ = stopCamera()
        }

        let (resolvedProfile, missing) = resolveOwnerProfile(
            config: config,
            override: ownerProfile,
            cameraName: cameraName,
            cameraOnMs: firstFrame.cameraOnMs,
            meanY: firstFrame.meanY
        )
        if let missing {
            _ = stopCamera()
            return missing
        }

        do {
            // Stage 1: run face rectangles + landmarks on Frame #1 without FeaturePrint yet
            // so we can stop the camera immediately on normal open-eye / away / no-face frames.
            let raw1 = try runVisionRequests(
                on: firstFrame.pixelBuffer,
                minConfidence: config.minFaceConfidence,
                extractFeaturePrint: false
            )
            let gate1 = evaluateAttentionGates(raw: raw1, config: config)

            // Blink-safe retry: ONLY when Frame #1 passed every other gate and failed solely on avgEAR.
            if gate1.failedOnlyEAR {
                // Zero Frame #1 immediately before waiting ~300 ms for the follow-up frame.
                zeroFirstIfNeeded()

                if let secondFrame = try? fetchSecondFrame() {
                    defer { PixelBufferMemory.zeroPixelBuffer(secondFrame.pixelBuffer) }
                    let cameraOnMs = stopCamera()

                    let raw2 = try runVisionRequests(
                        on: secondFrame.pixelBuffer,
                        minConfidence: config.minFaceConfidence,
                        extractFeaturePrint: config.ownerOnly
                    )
                    let gate2 = evaluateAttentionGates(raw: raw2, config: config)
                    let extraTag = gate2.passed ? ["blink_recovered"] : ["blink_retry_failed"]

                    return buildCheckResponse(
                        raw: raw2,
                        gate: gate2,
                        featureVector: raw2.featureVector,
                        totalVisionMs: raw1.visionMs + raw2.visionMs,
                        cameraOnMs: cameraOnMs,
                        meanY: secondFrame.meanY,
                        cameraName: cameraName,
                        config: config,
                        ownerProfile: resolvedProfile,
                        extraReasons: extraTag
                    )
                }

                // Follow-up frame failed/timed out; fall back safely to Frame #1 NOT_ATTENDING result.
                let cameraOnMs = stopCamera()
                return buildCheckResponse(
                    raw: raw1,
                    gate: gate1,
                    featureVector: nil,
                    totalVisionMs: raw1.visionMs,
                    cameraOnMs: cameraOnMs,
                    meanY: firstFrame.meanY,
                    cameraName: cameraName,
                    config: config,
                    ownerProfile: resolvedProfile
                )
            }

            // Normal 1-frame path: stop camera immediately BEFORE optional owner FeaturePrint.
            let cameraOnMs = stopCamera()

            var featureVector: [Float]?
            var totalVisionMs = raw1.visionMs
            if gate1.passed, config.ownerOnly, let primary = raw1.primaryFace {
                let fp = try runFeaturePrintOnly(
                    on: firstFrame.pixelBuffer,
                    faceBoundingBox: primary.boundingBox
                )
                featureVector = fp.vector
                totalVisionMs += fp.visionMs
            }

            return buildCheckResponse(
                raw: raw1,
                gate: gate1,
                featureVector: featureVector,
                totalVisionMs: totalVisionMs,
                cameraOnMs: cameraOnMs,
                meanY: firstFrame.meanY,
                cameraName: cameraName,
                config: config,
                ownerProfile: resolvedProfile
            )
        } catch {
            _ = stopCamera()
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
            let gate = evaluateAttentionGates(raw: raw, config: config)
            guard gate.passed, let vector = raw.featureVector, !vector.isEmpty else {
                var allReasons = gate.reasons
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
