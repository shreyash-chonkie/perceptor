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

final class SingleFrameCapture {
    private static let fastAcceptMeanY: Double = 20.0
    private static let maxWarmupFrames: Int = 8
    private static let warmupTimeoutMs: Double = 1500.0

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

    private static func makeSession(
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
        let queue = DispatchQueue(label: "com.shreyash.perceptor.vision.capture", qos: .userInitiated)
        let delegate = SingleFrameDelegate(
            fastAcceptMeanY: fastAcceptMeanY,
            maxWarmupFrames: maxWarmupFrames,
            warmupTimeoutMs: warmupTimeoutMs
        )
        let session = try makeSession(device: device, delegate: delegate, queue: queue)

        let startMs = MonotonicClock.nowMs()
        delegate.begin(startMs: startMs)
        session.startRunning()

        let waitResult = delegate.semaphore.wait(timeout: .now() + hardTimeoutSeconds)
        session.stopRunning()
        let cameraOnMs = MonotonicClock.nowMs() - startMs

        let result = queue.sync { delegate.finishAndTakeBuffer() }

        guard waitResult == .success, let buffer = result.buffer else {
            if let leftover = result.buffer {
                PixelBufferMemory.zeroPixelBuffer(leftover)
            }
            throw CaptureError.captureTimedOut
        }

        return CapturedFrame(
            pixelBuffer: buffer,
            meanY: result.meanY,
            cameraOnMs: cameraOnMs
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

private final class SingleFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let fastAcceptMeanY: Double
    private let maxWarmupFrames: Int
    private let warmupTimeoutMs: Double

    let semaphore = DispatchSemaphore(value: 0)

    private var startMs: Double = 0
    private var firstFrameMs: Double?
    private var frameCount: Int = 0
    private var bestBuffer: CVPixelBuffer?
    private var bestMeanY: Double = -1.0
    private var finished: Bool = false

    init(fastAcceptMeanY: Double, maxWarmupFrames: Int, warmupTimeoutMs: Double) {
        self.fastAcceptMeanY = fastAcceptMeanY
        self.maxWarmupFrames = maxWarmupFrames
        self.warmupTimeoutMs = warmupTimeoutMs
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
        frameCount += 1

        let meanY = PixelBufferMemory.computeYPlaneMeanLuma(pb)

        // Fast-accept Frame #1 (or any warm-up frame) once luminance meets threshold.
        if meanY >= fastAcceptMeanY {
            if let old = bestBuffer {
                PixelBufferMemory.zeroPixelBuffer(old)
            }
            bestBuffer = PixelBufferMemory.clonePixelBuffer(pb)
            bestMeanY = meanY
            finished = true
            semaphore.signal()
            return
        }

        // Dim-room auto-exposure warm-up: retain brightest frame seen so far, zeroing replaced buffer.
        if meanY >= bestMeanY {
            if let cloned = PixelBufferMemory.clonePixelBuffer(pb) {
                if let old = bestBuffer {
                    PixelBufferMemory.zeroPixelBuffer(old)
                }
                bestBuffer = cloned
                bestMeanY = meanY
            }
        }

        let warmupElapsed = now - (firstFrameMs ?? startMs)
        if frameCount >= maxWarmupFrames || warmupElapsed >= warmupTimeoutMs {
            finished = true
            semaphore.signal()
        }
    }

    func finishAndTakeBuffer() -> (buffer: CVPixelBuffer?, meanY: Double) {
        finished = true
        let buf = bestBuffer
        let luma = bestMeanY
        bestBuffer = nil
        return (buf, max(0.0, luma))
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

            let warmupElapsed = now - (firstFrameMs ?? startMs)
            if warmupFrameCount >= maxWarmupFrames || warmupElapsed >= warmupTimeoutMs {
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
            cameraOnMs: now - startMs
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
