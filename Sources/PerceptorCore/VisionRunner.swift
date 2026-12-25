import Foundation
import Darwin

public final class VisionRunner: @unchecked Sendable {
    private let explicitHelperPath: String?

    public init(helperPath: String? = nil) {
        self.explicitHelperPath = helperPath
    }

    private static func currentExecutableURL() -> URL? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else {
            return nil
        }

        let rawPath = String(cString: buffer)
        guard !rawPath.isEmpty else { return nil }
        return URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
    }

    public var resolvedHelperPath: String? {
        let fm = FileManager.default

        if let explicit = explicitHelperPath, !explicit.isEmpty, fm.isExecutableFile(atPath: explicit) {
            return explicit
        }

        // 1. Inside Perceptor.app bundle: Contents/Helpers/perceptor-vision
        let bundleHelper = Bundle.main.bundleURL
            .resolvingSymlinksInPath()
            .appendingPathComponent("Contents/Helpers/perceptor-vision")
            .path
        if fm.isExecutableFile(atPath: bundleHelper) {
            return bundleHelper
        }

        // 2. Real running executable path via _NSGetExecutablePath (safe under execvp/symlinks/any CWD),
        //    falling back to CommandLine.arguments[0].
        var candidateExecURLs: [URL] = []
        if let realExec = Self.currentExecutableURL() {
            candidateExecURLs.append(realExec)
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            candidateExecURLs.append(URL(fileURLWithPath: arg0).resolvingSymlinksInPath())
        }

        for execURL in candidateExecURLs {
            let execDir = execURL.deletingLastPathComponent()

            let sibling = execDir.appendingPathComponent("perceptor-vision").path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }

            let bundleRelativeHelper = execDir
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers/perceptor-vision")
                .path
            if fm.isExecutableFile(atPath: bundleRelativeHelper) {
                return bundleRelativeHelper
            }
        }

        // 3. SwiftPM build directories relative to current working directory
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        let releasePath = cwd.appendingPathComponent(".build/release/perceptor-vision").path
        if fm.isExecutableFile(atPath: releasePath) {
            return releasePath
        }
        let debugPath = cwd.appendingPathComponent(".build/debug/perceptor-vision").path
        if fm.isExecutableFile(atPath: debugPath) {
            return debugPath
        }

        return nil
    }

    public func runCheck(config: PerceptorConfig, timeoutSeconds: Double = 12.0) -> VisionCheckResponse {
        guard let helper = resolvedHelperPath else {
            return VisionCheckResponse(
                attending: false,
                signal: .error,
                error: "perceptor-vision helper not found",
                metrics: nil
            )
        }

        // Write config to an ephemeral temporary file so perceptor-vision uses the exact in-memory config.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("perceptor-cfg-\(UUID().uuidString).json")
        var args = ["--check"]
        var wroteTempConfig = false
        if (try? config.save(to: tempURL)) != nil {
            args.append(contentsOf: ["--config", tempURL.path])
            wroteTempConfig = true
        }
        defer {
            if wroteTempConfig {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let result = runHelper(executablePath: helper, arguments: args, timeoutSeconds: timeoutSeconds)
        if result.timedOut {
            return VisionCheckResponse(
                attending: false,
                signal: .error,
                error: "perceptor-vision timed out after \(String(format: "%.1f", timeoutSeconds))s",
                metrics: nil
            )
        }

        if let response = decodeJSON(VisionCheckResponse.self, from: result.stdout) {
            return response
        }

        let stderrText = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (stderrText?.isEmpty == false)
            ? stderrText!
            : "perceptor-vision exited with status \(result.exitCode) and invalid JSON"
        return VisionCheckResponse(
            attending: false,
            signal: .error,
            error: detail,
            metrics: nil
        )
    }

    public func runEnroll(samples: Int = 5, timeoutSeconds: Double = 20.0) -> VisionEnrollResponse {
        guard let helper = resolvedHelperPath else {
            return VisionEnrollResponse(
                success: false,
                sampleCount: 0,
                cameraName: nil,
                error: "perceptor-vision helper not found"
            )
        }

        let clampedSamples = max(1, samples)
        let result = runHelper(
            executablePath: helper,
            arguments: ["--enroll", "--samples", "\(clampedSamples)"],
            timeoutSeconds: timeoutSeconds
        )

        if result.timedOut {
            return VisionEnrollResponse(
                success: false,
                sampleCount: 0,
                cameraName: nil,
                error: "Enrollment timed out after \(String(format: "%.1f", timeoutSeconds))s"
            )
        }

        if let response = decodeJSON(VisionEnrollResponse.self, from: result.stdout) {
            return response
        }

        let stderrText = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (stderrText?.isEmpty == false)
            ? stderrText!
            : "perceptor-vision enroll exited with status \(result.exitCode)"
        return VisionEnrollResponse(
            success: false,
            sampleCount: 0,
            cameraName: nil,
            error: detail
        )
    }

    public func queryCameras(timeoutSeconds: Double = 5.0) -> VisionCamerasResponse? {
        guard let helper = resolvedHelperPath else {
            return nil
        }

        let result = runHelper(
            executablePath: helper,
            arguments: ["--cameras"],
            timeoutSeconds: timeoutSeconds
        )
        guard !result.timedOut else {
            return nil
        }
        return decodeJSON(VisionCamerasResponse.self, from: result.stdout)
    }

    public func requestCameraPermission(timeoutSeconds: Double = 60.0) -> VisionPermissionResponse? {
        guard let helper = resolvedHelperPath else {
            return nil
        }

        let result = runHelper(
            executablePath: helper,
            arguments: ["--request-permissions"],
            timeoutSeconds: timeoutSeconds
        )
        guard !result.timedOut else {
            return nil
        }
        return decodeJSON(VisionPermissionResponse.self, from: result.stdout)
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    private func runHelper(executablePath: String, arguments: [String], timeoutSeconds: Double) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let readGroup = DispatchGroup()
        let outputLock = NSLock()
        var stdoutData = Data()
        var stderrData = Data()

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            let errMsg = Data("Failed to launch \(executablePath): \(error.localizedDescription)".utf8)
            return ProcessResult(exitCode: -1, stdout: Data(), stderr: errMsg, timedOut: false)
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            outputLock.lock()
            stdoutData = data
            outputLock.unlock()
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            outputLock.lock()
            stderrData = data
            outputLock.unlock()
            readGroup.leave()
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + max(0.5, timeoutSeconds))
        var timedOut = false
        if waitResult == .timedOut {
            timedOut = true
            process.terminate()
            let grace = doneSemaphore.wait(timeout: .now() + 0.5)
            if grace == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = doneSemaphore.wait(timeout: .now() + 0.5)
            }
        }

        _ = readGroup.wait(timeout: .now() + 1.0)

        outputLock.lock()
        let finalOut = stdoutData
        let finalErr = stderrData
        outputLock.unlock()

        return ProcessResult(
            exitCode: timedOut ? -1 : process.terminationStatus,
            stdout: finalOut,
            stderr: finalErr,
            timedOut: timedOut
        )
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        guard !data.isEmpty else { return nil }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(type, from: data) {
            return decoded
        }
        let defaultDecoder = JSONDecoder()
        if let decoded = try? defaultDecoder.decode(type, from: data) {
            return decoded
        }
        // Fallback: find JSON object slice if any leading/trailing noise was printed
        if let text = String(data: data, encoding: .utf8),
           let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"),
           start <= end {
            let slice = Data(text[start...end].utf8)
            if let decoded = try? isoDecoder.decode(type, from: slice) {
                return decoded
            }
            return try? defaultDecoder.decode(type, from: slice)
        }
        return nil
    }
}
