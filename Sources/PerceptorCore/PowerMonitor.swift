import Foundation
import CoreAudio
import CoreGraphics
import Darwin
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

public final class PowerMonitor: @unchecked Sendable {
    private typealias IOPMCopyActivePMPreferencesFunc = @convention(c) () -> Unmanaged<CFDictionary>?

    private static let copyActivePMPreferences: IOPMCopyActivePMPreferencesFunc? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let sym = dlsym(handle, "IOPMCopyActivePMPreferences") else {
            return nil
        }
        return unsafeBitCast(sym, to: IOPMCopyActivePMPreferencesFunc.self)
    }()

    public init() {}

    public func currentPowerSource() -> String {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return "AC Power"
        }
        if let sourceType = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? {
            if sourceType.localizedCaseInsensitiveContains("Battery") {
                return "Battery Power"
            }
            if sourceType.localizedCaseInsensitiveContains("AC") {
                return "AC Power"
            }
            return sourceType
        }
        return "AC Power"
    }

    public func displaySleepTimeoutSeconds() -> Double {
        let powerSource = currentPowerSource()

        // 1. Live merged PM preferences via IOKit's IOPMCopyActivePMPreferences()
        if let fn = Self.copyActivePMPreferences,
           let cfDict = fn()?.takeRetainedValue() as? [String: Any],
           let minutes = extractDisplaySleepMinutes(from: cfDict, powerSource: powerSource) {
            return minutes * 60.0
        }

        // 2. Fallback: /Library/Preferences/com.apple.PowerManagement.plist (and host UUID plist)
        let candidatePaths = powerManagementPlistPaths()
        for path in candidatePaths {
            if let dict = NSDictionary(contentsOfFile: path) as? [String: Any] {
                if let custom = dict["Custom Profile"] as? [String: Any],
                   let minutes = extractDisplaySleepMinutes(from: custom, powerSource: powerSource) {
                    return minutes * 60.0
                }
                if let minutes = extractDisplaySleepMinutes(from: dict, powerSource: powerSource) {
                    return minutes * 60.0
                }
            }
        }

        return 180.0
    }

    private func extractDisplaySleepMinutes(from root: [String: Any], powerSource: String) -> Double? {
        let profile = (root[powerSource] as? [String: Any])
            ?? (root["AC Power"] as? [String: Any])
            ?? (root["Battery Power"] as? [String: Any])

        if let profile = profile {
            if let num = profile["Display Sleep Timer"] as? NSNumber {
                return num.doubleValue
            }
            if let num = profile["displaysleep"] as? NSNumber {
                return num.doubleValue
            }
        }
        if let num = root["Display Sleep Timer"] as? NSNumber {
            return num.doubleValue
        }
        return nil
    }

    private func powerManagementPlistPaths() -> [String] {
        var paths = ["/Library/Preferences/com.apple.PowerManagement.plist"]
        let dir = "/Library/Preferences"
        if let items = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            let uuidPlists = items
                .filter { $0.hasPrefix("com.apple.PowerManagement.") && $0.hasSuffix(".plist") && $0 != "com.apple.PowerManagement.plist" }
                .map { "\(dir)/\($0)" }
            paths.insert(contentsOf: uuidPlists, at: 0)
        }
        return paths
    }

    public func hidIdleSeconds() -> Double {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != IO_OBJECT_NULL else {
            return 0.0
        }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return 0.0
        }

        if let number = prop as? NSNumber {
            return Double(number.uint64Value) / 1_000_000_000.0
        }
        if let data = prop as? Data, data.count >= MemoryLayout<UInt64>.size {
            let nanoseconds = data.withUnsafeBytes { rawBuf -> UInt64 in
                rawBuf.load(as: UInt64.self)
            }
            return Double(nanoseconds) / 1_000_000_000.0
        }
        return 0.0
    }

    public func hasExternalDisplaySleepAssertion() -> Bool {
        var statusDictUnmanaged: Unmanaged<CFDictionary>?
        let kr = IOPMCopyAssertionsStatus(&statusDictUnmanaged)
        guard kr == kIOReturnSuccess,
              let dict = statusDictUnmanaged?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        if let count = dict["PreventUserIdleDisplaySleep"] as? NSNumber {
            return count.intValue > 0
        }
        return false
    }

    public func isScreenLockedOrOffConsole() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }

        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber, lockedNum.intValue != 0 {
            return true
        }

        if let onConsole = dict["kCGSSessionOnConsoleKey"] as? Bool, !onConsole {
            return true
        }
        if let onConsoleNum = dict["kCGSSessionOnConsoleKey"] as? NSNumber, onConsoleNum.intValue == 0 {
            return true
        }

        return false
    }

    public func isAllDisplaysAsleep() -> Bool {
        let maxDisplays: UInt32 = 16
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var count: UInt32 = 0
        let err = CGGetOnlineDisplayList(maxDisplays, &displayIDs, &count)
        guard err == .success else {
            return false
        }
        guard count > 0 else {
            return true
        }
        for i in 0..<Int(count) {
            if CGDisplayIsAsleep(displayIDs[i]) == 0 {
                return false
            }
        }
        return true
    }

    public func isAudioOutputRunning() -> Bool {
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            &dataSize
        )
        guard status == noErr, dataSize > 0 else {
            return false
        }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        )
        guard status == noErr else {
            return false
        }

        for deviceID in deviceIDs {
            guard deviceHasOutputStreams(deviceID) else { continue }

            var runningAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunning: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            let runStatus = AudioObjectGetPropertyData(
                deviceID,
                &runningAddress,
                0,
                nil,
                &runningSize,
                &isRunning
            )
            if runStatus == noErr && isRunning != 0 {
                return true
            }
        }

        return false
    }

    private func deviceHasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return false
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &streamAddress, 0, nil, &size, rawPtr) == noErr else {
            return false
        }

        let bufferList = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    @discardableResult
    public func declareUserActivity(reason: String = "Perceptor: user attending display") -> Bool {
        var assertionID: IOPMAssertionID = 0
        let kr = IOPMAssertionDeclareUserActivity(
            reason as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        return kr == kIOReturnSuccess
    }
}
