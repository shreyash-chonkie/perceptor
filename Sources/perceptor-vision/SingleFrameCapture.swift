import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation

enum CaptureError: Error, LocalizedError {
    case cannotCreateInput(String)
    case cannotAddInput
    case cannotAddOutput
    case captureTimedOut
    case bufferCloneFailed

    var errorDescription: String? {
        switch self {
        case .cannotCreateInput(let reason): return "Failed to open camera input: \(reason)"
        case .cannotAddInput: return "Failed to attach camera input to capture session"
        case .cannotAddOutput: return "Failed to attach video output to capture session"
        case .captureTimedOut: return "Timed out waiting for camera frame"
        case .bufferCloneFailed: return "Failed to copy temporary pixel buffer in RAM"
        }
    }
}

struct CapturedFrame {
    let pixelBuffer: CVPixelBuffer
    let meanY: Double
    let cameraOnMs: Double
    let capturedAtMs: Double

    init(
        pixelBuffer: CVPixelBuffer,
        meanY: Double,
        cameraOnMs: Double,
        capturedAtMs: Double = MonotonicClock.nowMs()
    ) {
        self.pixelBuffer = pixelBuffer
        self.meanY = meanY
        self.cameraOnMs = cameraOnMs
        self.capturedAtMs = capturedAtMs
    }
}

enum PixelBufferMemory {
    /// Computes subsampled Y-plane mean luminance (0...255) directly from a 420v CVPixelBuffer.
    static func computeYPlaneMeanLuma(_ buffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        if CVPixelBufferIsPlanar(buffer),
           let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) {
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            var sum: UInt64 = 0
            var count: UInt64 = 0
            for row in Swift.stride(from: 0, to: height, by: 2) {
                let rowPtr = yBase.advanced(by: row * bytesPerRow)
                for col in Swift.stride(from: 0, to: width, by: 2) {
                    sum += UInt64(rowPtr[col])
                    count += 1
                }
            }
            return count > 0 ? Double(sum) / Double(count) : 0.0
        }

        if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            var sum: UInt64 = 0
            var count: UInt64 = 0
            for row in Swift.stride(from: 0, to: height, by: 2) {
                let rowPtr = base.advanced(by: row * bytesPerRow)
                for col in Swift.stride(from: 0, to: width, by: 2) {
                    sum += UInt64(rowPtr[col])
                    count += 1
                }
            }
            return count > 0 ? Double(sum) / Double(count) : 0.0
        }

        return 0.0
    }

    /// Deep-copies a CVPixelBuffer in RAM so the capture session can stop immediately.
    static func clonePixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]

        var destinationOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            attributes as CFDictionary,
            &destinationOpt
        )
        guard status == kCVReturnSuccess, let destination = destinationOpt else {
            return nil
        }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }

        if CVPixelBufferIsPlanar(source) {
            let planeCount = CVPixelBufferGetPlaneCount(source)
            for plane in 0..<planeCount {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(destination, plane) else {
                    continue
                }
                let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
                let planeHeight = CVPixelBufferGetHeightOfPlane(source, plane)
                let copyBytes = min(srcStride, dstStride)
                for row in 0..<planeHeight {
                    memcpy(dstBase.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyBytes)
                }
            }
        } else if let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(destination) {
            let srcStride = CVPixelBufferGetBytesPerRow(source)
            let dstStride = CVPixelBufferGetBytesPerRow(destination)
            let copyBytes = min(srcStride, dstStride)
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * dstStride), srcBase.advanced(by: row * srcStride), copyBytes)
            }
        }

        return destination
    }

    /// Locks the pixel buffer and zeroes every byte across all planes immediately in RAM.
    static func zeroPixelBuffer(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        if CVPixelBufferIsPlanar(buffer) {
            let planeCount = CVPixelBufferGetPlaneCount(buffer)
            for plane in 0..<planeCount {
                if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
                    let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
                    if bytes > 0 {
                        memset(base, 0, bytes)
                    }
                }
            }
        } else if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytes = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
            if bytes > 0 {
                memset(base, 0, bytes)
            }
        }
    }
}

enum MonotonicClock {
    static func nowMs() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_UPTIME_RAW, &ts)
        return Double(ts.tv_sec) * 1000.0 + Double(ts.tv_nsec) / 1_000_000.0
    }
}

/// Manages a single AVCaptureSession for on-demand 640x480 420v grabs (initial Frame #1 fast-accept
/// plus an optional ~300 ms follow-up frame for blink-safe closed-eye verification without a second cold start).
final class LiveCaptureSession {
    private let session: AVCaptureSession
    private let queue: DispatchQueue
    private let delegate: DemandFrameDelegate
    private var startMs: Double = 0.0
    private var running: Bool = false
    private var stoppedCameraOnMs: Double = 0.0

    init(device: AVCaptureDevice) throws {
        let queue = DispatchQueue(label: "com.shreyash.perceptor.vision.capture", qos: .userInitiated)
        let delegate = DemandFrameDelegate(
            fastAcceptMeanY: SingleFrameCapture.fastAcceptMeanY,
            maxWarmupFrames: SingleFrameCapture.maxWarmupFrames,
            warmupTimeoutMs: SingleFrameCapture.warmupTimeoutMs
        )
        let session = try SingleFrameCapture.makeSession(device: device, delegate: delegate, queue: queue)
        self.session = session
        self.queue = queue
        self.delegate = delegate
    }

    deinit {
        _ = stop()
    }

    /// Starts the camera and grabs Frame #1 (fast-accept when meanY >= 20.0, else dim-room AE warm-up).
    /// Leaves the session open only until caller invokes `stop()` (or grabs a blink follow-up frame).
    func startAndGrabInitialFrame(hardTimeoutSeconds: Double = 4.0) throws -> CapturedFrame {
        let sem = DispatchSemaphore(value: 0)
        let t0 = MonotonicClock.nowMs()
        self.startMs = t0
        self.running = true

        queue.sync {
            delegate.armInitialWarmup(startMs: t0, semaphore: sem)
        }
        session.startRunning()

        let waitResult = sem.wait(timeout: .now() + hardTimeoutSeconds)
        let grabbed = queue.sync { delegate.takeResultAndSetIdle() }

        guard waitResult == .success, let buffer = grabbed.buffer else {
            if let leftover = grabbed.buffer {
                PixelBufferMemory.zeroPixelBuffer(leftover)
            }
            _ = stop()
            throw CaptureError.captureTimedOut
        }

        return CapturedFrame(
            pixelBuffer: buffer,
            meanY: grabbed.meanY,
            cameraOnMs: grabbed.capturedAtMs - t0,
            capturedAtMs: grabbed.capturedAtMs
        )
    }

    /// Grabs one follow-up frame from the already-running session at least `delayMs` after `previousFrameAtMs`.
    func grabFollowUpFrame(
        after previousFrameAtMs: Double,
        delayMs: Double = 300.0,
        hardTimeoutSeconds: Double = 2.0
    ) throws -> CapturedFrame {
        guard running else {
            throw CaptureError.captureTimedOut
        }

        let sem = DispatchSemaphore(value: 0)
        let now = MonotonicClock.nowMs()
        // Space at least 300 ms from Frame #1 (and at least 150 ms from now if Vision took longer).
        let notBeforeMs = max(previousFrameAtMs + delayMs, now + 150.0)

        queue.sync {
            delegate.armFollowUp(notBeforeMs: notBeforeMs, semaphore: sem)
        }

        let waitResult = sem.wait(timeout: .now() + hardTimeoutSeconds)
        let grabbed = queue.sync { delegate.takeResultAndSetIdle() }

        guard waitResult == .success, let buffer = grabbed.buffer else {
            if let leftover = grabbed.buffer {
                PixelBufferMemory.zeroPixelBuffer(leftover)
            }
            throw CaptureError.captureTimedOut
        }

        return CapturedFrame(
            pixelBuffer: buffer,
            meanY: grabbed.meanY,
            cameraOnMs: grabbed.capturedAtMs - startMs,
            capturedAtMs: grabbed.capturedAtMs
        )
    }

    /// Immediately stops the capture session and zeroes any uncollected buffer in RAM. Idempotent.
    @discardableResult
    func stop() -> Double {
        if running {
            session.stopRunning()
            stoppedCameraOnMs = MonotonicClock.nowMs() - startMs
            running = false
            queue.sync {
                delegate.cleanup()
            }
        }
        return stoppedCameraOnMs
    }
}

final class SingleFrameCapture {
    static let fastAcceptMeanY: Double = 35.0
    static let maxWarmupFrames: Int = 5
    static let warmupTimeoutMs: Double = 600.0
    static let aeStabilizeDeltaY: Double = 1.5

    private static func configureDeviceFormat(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let targetPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if let exact = device.formats.first(where: { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                return dims.width == 640 && dims.height == 480 && subType == targetPixelFormat
            }) {
                device.activeFormat = exact
                return
            }

            // Fallback: pick lowest-resolution native 420v format >= 640 wide if exact 640x480 is absent.
            let fallback = device.formats
                .filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == targetPixelFormat }
                .sorted { lhs, rhs in
                    let dl = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
                    let dr = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
                    return (Int(dl.width) * Int(dl.height)) < (Int(dr.width) * Int(dr.height))
                }
                .first { format in
                    let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                    return dims.width >= 640 && dims.height >= 360
                }
            if let fallback {
                device.activeFormat = fallback
            }
        } catch {
            // Proceeding with default activeFormat; output videoSettings still enforces 420v.
        }
    }

    static func makeSession(
        device: AVCaptureDevice,
        delegate: AVCaptureVideoDataOutputSampleBufferDelegate,
        queue: DispatchQueue
    ) throws -> AVCaptureSession {
        configureDeviceFormat(device)

        let session = AVCaptureSession()
        session.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            session.commitConfiguration()
            throw CaptureError.cannotCreateInput(error.localizedDescription)
        }

        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw CaptureError.cannotAddInput
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        output.setSampleBufferDelegate(delegate, queue: queue)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw CaptureError.cannotAddOutput
        }
        session.addOutput(output)
        session.commitConfiguration()

        return session
    }

    /// Captures a single 640x480 420v frame with Frame #1 fast-accept (meanY >= 20.0),
    /// falling back to up to 8 warm-up frames / 1.5s AE window in dim rooms, then stops the camera immediately.
    static func captureSingleFrame(
        device: AVCaptureDevice,
        hardTimeoutSeconds: Double = 4.0
    ) throws -> CapturedFrame {
        let liveSession = try LiveCaptureSession(device: device)
        let frame = try liveSession.startAndGrabInitialFrame(hardTimeoutSeconds: hardTimeoutSeconds)
        let cameraOnMs = liveSession.stop()
        return CapturedFrame(
            pixelBuffer: frame.pixelBuffer,
            meanY: frame.meanY,
            cameraOnMs: cameraOnMs,
            capturedAtMs: frame.capturedAtMs
        )
    }

    /// Keeps a single AVCaptureSession open while grabbing spaced frames for multi-sample enrollment,
    /// avoiding repeated cold camera starts. Every delivered frame MUST be zeroed by the caller.
    static func captureSpacedFrames(
        device: AVCaptureDevice,
        maxDeliveredFrames: Int,
        intervalSeconds: Double = 0.7,
        hardTimeoutSeconds: Double = 15.0,
        onFrame: @escaping (CapturedFrame) -> Bool
    ) throws {
        let queue = DispatchQueue(label: "com.shreyash.perceptor.vision.enroll", qos: .userInitiated)
        let delegate = SpacedEnrollmentDelegate(
            fastAcceptMeanY: fastAcceptMeanY,
            maxWarmupFrames: maxWarmupFrames,
            warmupTimeoutMs: warmupTimeoutMs,
            intervalMs: intervalSeconds * 1000.0,
            maxDeliveredFrames: maxDeliveredFrames,
            onFrame: onFrame
        )
        let session = try makeSession(device: device, delegate: delegate, queue: queue)

        let startMs = MonotonicClock.nowMs()
        delegate.begin(startMs: startMs)
        session.startRunning()
        defer {
            session.stopRunning()
            queue.sync { delegate.cleanup() }
        }

        _ = delegate.semaphore.wait(timeout: .now() + hardTimeoutSeconds)
    }
}

private final class DemandFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private enum Mode {
        case idle
        case initialWarmup(startMs: Double, semaphore: DispatchSemaphore)
        case followUp(notBeforeMs: Double, semaphore: DispatchSemaphore)
    }

    private let fastAcceptMeanY: Double
    private let maxWarmupFrames: Int
    private let warmupTimeoutMs: Double

    private var mode: Mode = .idle
    private var firstFrameMs: Double?
    private var frameCount: Int = 0
    private var previousMeanY: Double?
    private var bestBuffer: CVPixelBuffer?
    private var bestMeanY: Double = -1.0
    private var capturedAtMs: Double = 0.0

    init(fastAcceptMeanY: Double, maxWarmupFrames: Int, warmupTimeoutMs: Double) {
        self.fastAcceptMeanY = fastAcceptMeanY
        self.maxWarmupFrames = maxWarmupFrames
        self.warmupTimeoutMs = warmupTimeoutMs
    }

    func armInitialWarmup(startMs: Double, semaphore: DispatchSemaphore) {
        clearBufferedFrame()
        firstFrameMs = nil
        frameCount = 0
        previousMeanY = nil
        capturedAtMs = startMs
        mode = .initialWarmup(startMs: startMs, semaphore: semaphore)
    }

    func armFollowUp(notBeforeMs: Double, semaphore: DispatchSemaphore) {
        clearBufferedFrame()
        capturedAtMs = notBeforeMs
        mode = .followUp(notBeforeMs: notBeforeMs, semaphore: semaphore)
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        switch mode {
        case .idle:
            return

        case .initialWarmup(let startMs, let semaphore):
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let now = MonotonicClock.nowMs()
            if firstFrameMs == nil {
                firstFrameMs = now
            }
            frameCount += 1

            let meanY = PixelBufferMemory.computeYPlaneMeanLuma(pb)

            // Fast-accept Frame #1 (or any warm-up frame) once luminance meets threshold.
            if meanY >= fastAcceptMeanY {
                clearBufferedFrame()
                bestBuffer = PixelBufferMemory.clonePixelBuffer(pb)
                bestMeanY = meanY
                capturedAtMs = now
                mode = .idle
                semaphore.signal()
                return
            }

            // Dim-room auto-exposure warm-up: retain brightest frame seen so far, zeroing replaced buffer.
            if meanY >= bestMeanY, let cloned = PixelBufferMemory.clonePixelBuffer(pb) {
                clearBufferedFrame()
                bestBuffer = cloned
                bestMeanY = meanY
                capturedAtMs = now
            }

            let stabilized: Bool
            if frameCount > 2, let prev = previousMeanY {
                stabilized = abs(meanY - prev) < SingleFrameCapture.aeStabilizeDeltaY
            } else {
                stabilized = false
            }
            previousMeanY = meanY

            let warmupElapsed = now - (firstFrameMs ?? startMs)
            if stabilized || frameCount >= maxWarmupFrames || warmupElapsed >= warmupTimeoutMs {
                mode = .idle
                semaphore.signal()
            }

        case .followUp(let notBeforeMs, let semaphore):
            let now = MonotonicClock.nowMs()
            guard now >= notBeforeMs else { return }
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            guard let cloned = PixelBufferMemory.clonePixelBuffer(pb) else { return }

            clearBufferedFrame()
            bestBuffer = cloned
            bestMeanY = PixelBufferMemory.computeYPlaneMeanLuma(pb)
            capturedAtMs = now
            mode = .idle
            semaphore.signal()
        }
    }

    func takeResultAndSetIdle() -> (buffer: CVPixelBuffer?, meanY: Double, capturedAtMs: Double) {
        mode = .idle
        let buf = bestBuffer
        let luma = max(0.0, bestMeanY)
        let ts = capturedAtMs
        bestBuffer = nil
        bestMeanY = -1.0
        return (buf, luma, ts)
    }

    func cleanup() {
        mode = .idle
        clearBufferedFrame()
    }

    private func clearBufferedFrame() {
        if let old = bestBuffer {
            PixelBufferMemory.zeroPixelBuffer(old)
            bestBuffer = nil
        }
        bestMeanY = -1.0
    }
}

private final class SpacedEnrollmentDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let fastAcceptMeanY: Double
    private let maxWarmupFrames: Int
    private let warmupTimeoutMs: Double
    private let intervalMs: Double
    private let maxDeliveredFrames: Int
    private let onFrame: (CapturedFrame) -> Bool

    let semaphore = DispatchSemaphore(value: 0)

    private var startMs: Double = 0
    private var firstFrameMs: Double?
    private var warmupFrameCount: Int = 0
    private var previousWarmupMeanY: Double?
    private var warmupComplete: Bool = false
    private var bestWarmupBuffer: CVPixelBuffer?
    private var bestWarmupMeanY: Double = -1.0

    private var lastDeliveredMs: Double = -1.0
    private var deliveredCount: Int = 0
    private var finished: Bool = false

    init(
        fastAcceptMeanY: Double,
        maxWarmupFrames: Int,
        warmupTimeoutMs: Double,
        intervalMs: Double,
        maxDeliveredFrames: Int,
        onFrame: @escaping (CapturedFrame) -> Bool
    ) {
        self.fastAcceptMeanY = fastAcceptMeanY
        self.maxWarmupFrames = maxWarmupFrames
        self.warmupTimeoutMs = warmupTimeoutMs
        self.intervalMs = intervalMs
        self.maxDeliveredFrames = maxDeliveredFrames
        self.onFrame = onFrame
    }

    func begin(startMs: Double) {
        self.startMs = startMs
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if finished { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = MonotonicClock.nowMs()
        if firstFrameMs == nil {
            firstFrameMs = now
        }

        if !warmupComplete {
            warmupFrameCount += 1
            let meanY = PixelBufferMemory.computeYPlaneMeanLuma(pb)

            if meanY >= fastAcceptMeanY {
                if let old = bestWarmupBuffer {
                    PixelBufferMemory.zeroPixelBuffer(old)
                    bestWarmupBuffer = nil
                }
                warmupComplete = true
                deliver(pixelBuffer: pb, meanY: meanY, now: now)
                return
            }

            if meanY >= bestWarmupMeanY, let cloned = PixelBufferMemory.clonePixelBuffer(pb) {
                if let old = bestWarmupBuffer {
                    PixelBufferMemory.zeroPixelBuffer(old)
                }
                bestWarmupBuffer = cloned
                bestWarmupMeanY = meanY
            }

            let stabilized: Bool
            if warmupFrameCount > 2, let prev = previousWarmupMeanY {
                stabilized = abs(meanY - prev) < SingleFrameCapture.aeStabilizeDeltaY
            } else {
                stabilized = false
            }
            previousWarmupMeanY = meanY

            let warmupElapsed = now - (firstFrameMs ?? startMs)
            if stabilized || warmupFrameCount >= maxWarmupFrames || warmupElapsed >= warmupTimeoutMs {
                warmupComplete = true
                if let best = bestWarmupBuffer {
                    let luma = bestWarmupMeanY
                    bestWarmupBuffer = nil
                    deliverCloned(buffer: best, meanY: luma, now: now)
                }
            }
            return
        }

        guard (now - lastDeliveredMs) >= intervalMs else { return }
        let meanY = PixelBufferMemory.computeYPlaneMeanLuma(pb)
        deliver(pixelBuffer: pb, meanY: meanY, now: now)
    }

    private func deliver(pixelBuffer: CVPixelBuffer, meanY: Double, now: Double) {
        guard let cloned = PixelBufferMemory.clonePixelBuffer(pixelBuffer) else { return }
        deliverCloned(buffer: cloned, meanY: meanY, now: now)
    }

    private func deliverCloned(buffer: CVPixelBuffer, meanY: Double, now: Double) {
        lastDeliveredMs = now
        deliveredCount += 1

        let frame = CapturedFrame(
            pixelBuffer: buffer,
            meanY: meanY,
            cameraOnMs: now - startMs,
            capturedAtMs: now
        )
        let shouldContinue = onFrame(frame)
        if !shouldContinue || deliveredCount >= maxDeliveredFrames {
            finished = true
            semaphore.signal()
        }
    }

    func cleanup() {
        finished = true
        if let leftover = bestWarmupBuffer {
            PixelBufferMemory.zeroPixelBuffer(leftover)
            bestWarmupBuffer = nil
        }
    }
}
