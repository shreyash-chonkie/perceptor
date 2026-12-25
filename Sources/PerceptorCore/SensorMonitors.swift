import Foundation
import CoreGraphics
import Darwin
import IOKit
import IOKit.hid

public struct ClamshellState: Equatable, Sendable {
    public let isClamshell: Bool
    public let builtInDisplayOnline: Bool
    public let lidAngleDegrees: Double?
    public let currentLux: Int?

    public init(
        isClamshell: Bool,
        builtInDisplayOnline: Bool,
        lidAngleDegrees: Double?,
        currentLux: Int?
    ) {
        self.isClamshell = isClamshell
        self.builtInDisplayOnline = builtInDisplayOnline
        self.lidAngleDegrees = lidAngleDegrees
        self.currentLux = currentLux
    }

    /// Normalizes raw MagAlpha lid angle readings (which wrap near 360° when closed, e.g., 359° -> -1°).
    public static func normalizeLidAngle(_ rawDegrees: Double) -> Double {
        return rawDegrees > 350.0 ? (rawDegrees - 360.0) : rawDegrees
    }
}

private final class MultitouchContactState {
    static let shared = MultitouchContactState()
    let probeLock = NSLock()
    private let flagLock = NSLock()
    private var _detected: Bool = false

    func reset() {
        flagLock.lock()
        _detected = false
        flagLock.unlock()
    }

    func markDetected() {
        flagLock.lock()
        _detected = true
        flagLock.unlock()
    }

    func isDetected() -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return _detected
    }
}

private let multitouchContactCallback: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32 = { _, _, numTouches, _, _ in
    if numTouches > 0 {
        MultitouchContactState.shared.markDetected()
    }
    return 0
}

private final class AccelSampleCollector {
    var samples: [(Double, Double, Double)] = []
}

private let spuAccelReportCallback: IOHIDReportCallback = { context, _, _, _, _, report, reportLength in
    guard let context = context, reportLength >= 18 else { return }
    let collector = Unmanaged<AccelSampleCollector>.fromOpaque(context).takeUnretainedValue()

    // 22-byte SPU accelerometer report: Q16.16 signed int32_le X, Y, Z at byte offsets 6, 10, 14
    func readInt32LE(offset: Int) -> Int32 {
        let b0 = UInt32(report[offset])
        let b1 = UInt32(report[offset + 1]) << 8
        let b2 = UInt32(report[offset + 2]) << 16
        let b3 = UInt32(report[offset + 3]) << 24
        return Int32(bitPattern: b0 | b1 | b2 | b3)
    }

    let x = Double(readInt32LE(offset: 6)) / 65536.0
    let y = Double(readInt32LE(offset: 10)) / 65536.0
    let z = Double(readInt32LE(offset: 14)) / 65536.0
    collector.samples.append((x, y, z))
}

public enum HardwareProbe {
    private static let spuLock = NSLock()

    // MARK: - Clamshell, Lid Angle & ALS

    public static func readClamshellState() -> ClamshellState {
        let isClamshell = readAppleClamshellState()
        let builtInOnline = isBuiltInDisplayOnline()
        let lidAngle = readLidAngleDegrees()
        let lux = readCurrentLux()

        return ClamshellState(
            isClamshell: isClamshell,
            builtInDisplayOnline: builtInOnline,
            lidAngleDegrees: lidAngle,
            currentLux: lux
        )
    }

    private static func readAppleClamshellState() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else {
            return false
        }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }

        if let boolVal = prop as? Bool {
            return boolVal
        }
        if let numVal = prop as? NSNumber {
            return numVal.boolValue
        }
        return false
    }

    private static func isBuiltInDisplayOnline() -> Bool {
        let maxDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(maxDisplays, &displayIDs, &count) == .success else {
            return false
        }
        for i in 0..<Int(count) {
            if CGDisplayIsBuiltin(displayIDs[i]) != 0 {
                return true
            }
        }
        return false
    }

    private static func readLidAngleDegrees() -> Double? {
        guard let service = findMatchingHIDService(
            className: "AppleSPUHIDDevice",
            usagePage: 0x0020,
            usage: 0x8A
        ) else {
            return nil
        }
        defer { IOObjectRelease(service) }

        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
            return nil
        }
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return nil
        }
        defer { _ = IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

        var report = [UInt8](repeating: 0, count: 8)
        var reportLength: CFIndex = report.count
        let kr = IOHIDDeviceGetReport(
            device,
            kIOHIDReportTypeFeature,
            1,
            &report,
            &reportLength
        )
        guard kr == kIOReturnSuccess, reportLength >= 2 else {
            return nil
        }

        let rawAngle: UInt16
        if reportLength >= 3 && report[0] == 1 {
            rawAngle = UInt16(report[1]) | (UInt16(report[2]) << 8)
        } else {
            rawAngle = UInt16(report[0]) | (UInt16(report[1]) << 8)
        }

        return ClamshellState.normalizeLidAngle(Double(rawAngle))
    }

    private static func readCurrentLux() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSPUVD6286"))
        guard service != IO_OBJECT_NULL else {
            return nil
        }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "CurrentLux" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return (prop as? NSNumber)?.intValue
    }

    // MARK: - SPU Power-Safe Reset (CRITICAL)

    /// Explicitly stops SPU accelerometer (0xFF00/3) and gyroscope (0xFF00/9) streaming by writing
    /// `ReportInterval = 0`, `SensorPropertyReportingState = 0`, and `SensorPropertyPowerState = 0`.
    public static func resetAllSPUAccelGyro() {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSPUHIDDriver"),
            &iterator
        ) == kIOReturnSuccess else {
            return
        }
        defer { IOObjectRelease(iterator) }

        let zero = NSNumber(value: Int32(0))
        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            guard let usagePage = readIntProperty(service, key: "PrimaryUsagePage"),
                  let usage = readIntProperty(service, key: "PrimaryUsage"),
                  usagePage == 0xFF00,
                  (usage == 3 || usage == 9) else {
                continue
            }

            IORegistryEntrySetCFProperty(service, "ReportInterval" as CFString, zero)
            IORegistryEntrySetCFProperty(service, "SensorPropertyReportingState" as CFString, zero)
            IORegistryEntrySetCFProperty(service, "SensorPropertyPowerState" as CFString, zero)
        }
    }

    // MARK: - Multitouch Resting Contact (Laptop Mode)

    private typealias MTDeviceCreateListFunc = @convention(c) () -> Unmanaged<CFArray>?
    private typealias MTRegisterContactFrameCallbackFunc = @convention(c) (
        UnsafeMutableRawPointer,
        @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    ) -> Void
    private typealias MTUnregisterContactFrameCallbackFunc = @convention(c) (
        UnsafeMutableRawPointer,
        @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    ) -> Void
    private typealias MTDeviceStartFunc = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    private typealias MTDeviceStopFunc = @convention(c) (UnsafeMutableRawPointer) -> Void

    private struct MultitouchAPI {
        let createList: MTDeviceCreateListFunc
        let registerCallback: MTRegisterContactFrameCallbackFunc
        let unregisterCallback: MTUnregisterContactFrameCallbackFunc
        let start: MTDeviceStartFunc
        let stop: MTDeviceStopFunc

        static let shared: MultitouchAPI? = {
            guard let handle = dlopen(
                "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport",
                RTLD_LAZY
            ) else {
                return nil
            }
            guard let sCreate = dlsym(handle, "MTDeviceCreateList"),
                  let sReg = dlsym(handle, "MTRegisterContactFrameCallback"),
                  let sUnreg = dlsym(handle, "MTUnregisterContactFrameCallback"),
                  let sStart = dlsym(handle, "MTDeviceStart"),
                  let sStop = dlsym(handle, "MTDeviceStop") else {
                return nil
            }
            return MultitouchAPI(
                createList: unsafeBitCast(sCreate, to: MTDeviceCreateListFunc.self),
                registerCallback: unsafeBitCast(sReg, to: MTRegisterContactFrameCallbackFunc.self),
                unregisterCallback: unsafeBitCast(sUnreg, to: MTUnregisterContactFrameCallbackFunc.self),
                start: unsafeBitCast(sStart, to: MTDeviceStartFunc.self),
                stop: unsafeBitCast(sStop, to: MTDeviceStopFunc.self)
            )
        }()
    }

    public static func checkMultitouchRestingContact(durationSeconds: Double = 0.2) -> Bool {
        guard let api = MultitouchAPI.shared else {
            return false
        }

        let state = MultitouchContactState.shared
        state.probeLock.lock()
        defer { state.probeLock.unlock() }

        state.reset()

        guard let cfList = api.createList()?.takeRetainedValue() else {
            return false
        }
        let count = CFArrayGetCount(cfList)
        guard count > 0 else {
            return false
        }

        var devices: [UnsafeMutableRawPointer] = []
        devices.reserveCapacity(count)
        for idx in 0..<count {
            if let raw = CFArrayGetValueAtIndex(cfList, idx) {
                devices.append(UnsafeMutableRawPointer(mutating: raw))
            }
        }
        guard !devices.isEmpty else {
            return false
        }

        for dev in devices {
            api.registerCallback(dev, multitouchContactCallback)
            api.start(dev, 0)
        }

        defer {
            for dev in devices {
                api.unregisterCallback(dev, multitouchContactCallback)
                api.stop(dev)
            }
        }

        let clampedDuration = max(0.02, min(durationSeconds, 2.0))
        let deadline = Date().addingTimeInterval(clampedDuration)
        while Date() < deadline {
            if state.isDetected() {
                return true
            }
            usleep(10_000) // 10 ms poll granularity
        }

        return state.isDetected()
    }

    // MARK: - SPU Accelerometer Burst (Laptop Mode)

    public static func sampleSPUAccelerometerRMS(durationSeconds: Double = 1.5) -> (rmsG: Double, sampleCount: Int) {
        spuLock.lock()
        defer {
            resetAllSPUAccelGyro()
            spuLock.unlock()
        }

        guard let driverService = findMatchingHIDService(
            className: "AppleSPUHIDDriver",
            usagePage: 0xFF00,
            usage: 3
        ) else {
            return (0.0, 0)
        }
        defer { IOObjectRelease(driverService) }

        guard let deviceService = findMatchingHIDService(
            className: "AppleSPUHIDDevice",
            usagePage: 0xFF00,
            usage: 3
        ) else {
            return (0.0, 0)
        }
        defer { IOObjectRelease(deviceService) }

        guard let hidDevice = IOHIDDeviceCreate(kCFAllocatorDefault, deviceService) else {
            return (0.0, 0)
        }
        guard IOHIDDeviceOpen(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return (0.0, 0)
        }

        let reportBufferSize = 64
        let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportBufferSize)
        reportBuffer.initialize(repeating: 0, count: reportBufferSize)

        let collector = AccelSampleCollector()
        guard let runLoop = CFRunLoopGetCurrent() else {
            reportBuffer.deallocate()
            _ = IOHIDDeviceClose(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone))
            return (0.0, 0)
        }
        let mode = CFRunLoopMode.defaultMode.rawValue

        IOHIDDeviceRegisterInputReportCallback(
            hidDevice,
            reportBuffer,
            reportBufferSize,
            spuAccelReportCallback,
            Unmanaged.passUnretained(collector).toOpaque()
        )
        IOHIDDeviceScheduleWithRunLoop(hidDevice, runLoop, mode)

        defer {
            IOHIDDeviceRegisterInputReportCallback(hidDevice, reportBuffer, reportBufferSize, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(hidDevice, runLoop, mode)
            _ = IOHIDDeviceClose(hidDevice, IOOptionBits(kIOHIDOptionsTypeNone))
            reportBuffer.deallocate()
        }

        // Enable 100 Hz streaming (10,000 µs interval)
        let one = NSNumber(value: Int32(1))
        let intervalUs = NSNumber(value: Int32(10_000))
        IORegistryEntrySetCFProperty(driverService, "SensorPropertyReportingState" as CFString, one)
        IORegistryEntrySetCFProperty(driverService, "SensorPropertyPowerState" as CFString, one)
        IORegistryEntrySetCFProperty(driverService, "ReportInterval" as CFString, intervalUs)

        let clampedDuration = max(0.1, min(durationSeconds, 10.0))
        let deadline = Date().addingTimeInterval(clampedDuration)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                break
            }
            _ = CFRunLoopRunInMode(.defaultMode, min(remaining, 0.1), false)
        }

        return compute3DACRMS(samples: collector.samples)
    }

    internal static func compute3DACRMS(samples: [(Double, Double, Double)]) -> (rmsG: Double, sampleCount: Int) {
        let n = samples.count
        guard n >= 2 else {
            return (0.0, n)
        }

        var sumX = 0.0
        var sumY = 0.0
        var sumZ = 0.0
        for s in samples {
            sumX += s.0
            sumY += s.1
            sumZ += s.2
        }
        let invN = 1.0 / Double(n)
        let meanX = sumX * invN
        let meanY = sumY * invN
        let meanZ = sumZ * invN

        var sumSq = 0.0
        for s in samples {
            let dx = s.0 - meanX
            let dy = s.1 - meanY
            let dz = s.2 - meanZ
            sumSq += dx * dx + dy * dy + dz * dz
        }

        return ((sumSq * invN).squareRoot(), n)
    }

    // MARK: - IOKit Helpers

    private static func findMatchingHIDService(className: String, usagePage: Int, usage: Int) -> io_service_t? {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching(className),
            &iterator
        ) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != IO_OBJECT_NULL {
            if readIntProperty(service, key: "PrimaryUsagePage") == usagePage,
               readIntProperty(service, key: "PrimaryUsage") == usage {
                return service
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return nil
    }

    private static func readIntProperty(_ service: io_registry_entry_t, key: String) -> Int? {
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return (prop as? NSNumber)?.intValue
    }
}
