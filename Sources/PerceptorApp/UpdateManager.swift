import AppKit
import Foundation
import PerceptorCore

struct ReleaseInfo {
    let version: String
    let zipURL: URL
}

enum UpdateCheckOutcome {
    case updateAvailable(ReleaseInfo)
    case upToDate(currentVersion: String)
    case failed(String)
}

/// Strictly opt-in updater. Makes zero network requests unless the user explicitly clicks
/// "Check for Updates" or enables "Automatic Updates".
final class UpdateManager {
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/shreyash-chonkie/perceptor/releases/latest")!
    private static let fallbackZipURL = URL(string: "https://github.com/shreyash-chonkie/perceptor/releases/latest/download/Perceptor-arm64.zip")!
    private static let lastUpdateCheckKey = "com.shreyash.perceptor.lastUpdateCheckAt"
    private static let checkIntervalSeconds: TimeInterval = 24 * 60 * 60
    private static let wakeCatchUpDelaySeconds: TimeInterval = 15.0

    private let engine: PerceptorEngine
    private let queue = DispatchQueue(label: "com.shreyash.perceptor.updater", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var wakeWorkItem: DispatchWorkItem?
    private var isChecking = false

    init(engine: PerceptorEngine) {
        self.engine = engine
    }

    deinit {
        stopAutomaticChecks()
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
    }

    func syncAutomaticUpdatesSchedule(enabled: Bool) {
        if enabled {
            startAutomaticChecks()
        } else {
            stopAutomaticChecks()
        }
    }

    private var lastUpdateCheckDate: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: Self.lastUpdateCheckKey)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let date = newValue {
                UserDefaults.standard.set(date.timeIntervalSince1970, forKey: Self.lastUpdateCheckKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastUpdateCheckKey)
            }
        }
    }

    private func secondsUntilNextWallClockCheck(now: Date = Date()) -> TimeInterval {
        guard let last = lastUpdateCheckDate else {
            return 0.0
        }
        let elapsed = max(0.0, now.timeIntervalSince(last))
        return max(0.0, Self.checkIntervalSeconds - elapsed)
    }

    private func startAutomaticChecks() {
        stopAutomaticChecks()
        let initialDelay = max(30.0, secondsUntilNextWallClockCheck())
        scheduleTimer(after: initialDelay)
    }

    private func scheduleTimer(after delay: TimeInterval) {
        timer?.setEventHandler {}
        timer?.cancel()
        let newTimer = DispatchSource.makeTimerSource(queue: queue)
        newTimer.schedule(
            deadline: .now() + max(15.0, delay),
            repeating: Self.checkIntervalSeconds,
            leeway: .seconds(60)
        )
        newTimer.setEventHandler { [weak self] in
            self?.checkForUpdates(interactive: false, completion: nil)
        }
        newTimer.resume()
        timer = newTimer
    }

    /// Called on system wake from sleep. If >= 24 wall-clock hours elapsed while asleep,
    /// triggers a catch-up update check ~15s after wake so Wi-Fi has time to reconnect.
    func handleSystemWake() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.engine.config.autoUpdateEnabled else { return }

            let remaining = self.secondsUntilNextWallClockCheck()
            if remaining <= 0.0 {
                self.wakeWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.engine.config.autoUpdateEnabled else { return }
                    self.checkForUpdates(interactive: false, completion: nil)
                }
                self.wakeWorkItem = work
                self.queue.asyncAfter(deadline: .now() + Self.wakeCatchUpDelaySeconds, execute: work)
                self.scheduleTimer(after: Self.checkIntervalSeconds)
            } else {
                // Re-align timer to accurate remaining wall-clock time after sleep
                self.scheduleTimer(after: remaining)
            }
        }
    }

    func stopAutomaticChecks() {
        wakeWorkItem?.cancel()
        wakeWorkItem = nil
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    func checkForUpdates(interactive: Bool, completion: ((UpdateCheckOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.isChecking else { return }
            self.isChecking = true

            let outcome = self.fetchLatestRelease()
            self.isChecking = false

            // Persist wall-clock timestamp on any successful check (leave unset on transient network failure)
            switch outcome {
            case .updateAvailable, .upToDate:
                self.lastUpdateCheckDate = Date()
            case .failed:
                break
            }

            DispatchQueue.main.async {
                completion?(outcome)
                switch outcome {
                case .updateAvailable(let release):
                    self.presentUpdateModal(release: release)
                case .upToDate(let current):
                    if interactive {
                        NSApp.activate(ignoringOtherApps: true)
                        let alert = NSAlert()
                        alert.alertStyle = .informational
                        alert.messageText = "Perceptor is up to date"
                        alert.informativeText = "You are running version \(current)."
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    }
                case .failed(let message):
                    if interactive {
                        NSApp.activate(ignoringOtherApps: true)
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "Could not check for updates"
                        alert.informativeText = message
                        alert.addButton(withTitle: "OK")
                        alert.runModal()
                    }
                }
            }
        }
    }

    private func fetchLatestRelease() -> UpdateCheckOutcome {
        var request = URLRequest(url: Self.latestReleaseAPI)
        request.timeoutInterval = 10.0
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Perceptor/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let semaphore = DispatchSemaphore(value: 0)
        var fetchedData: Data?
        var fetchedResponse: URLResponse?
        var fetchedError: Error?

        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            fetchedData = data
            fetchedResponse = response
            fetchedError = error
            semaphore.signal()
        }
        task.resume()

        guard semaphore.wait(timeout: .now() + 12.0) == .success else {
            task.cancel()
            return .failed("The update check timed out.")
        }

        if let error = fetchedError {
            return .failed(error.localizedDescription)
        }
        if let http = fetchedResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return .failed("GitHub returned status \(http.statusCode).")
        }
        guard let data = fetchedData,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String else {
            return .failed("Could not read release information.")
        }

        let latestVersion = Self.normalizeVersion(tagName)
        let current = Self.normalizeVersion(currentVersion)

        guard Self.isNewerVersion(latestVersion, than: current) else {
            return .upToDate(currentVersion: current)
        }

        var zipURL = Self.fallbackZipURL
        if let assets = json["assets"] as? [[String: Any]] {
            for asset in assets {
                if let name = asset["name"] as? String,
                   name == "Perceptor-arm64.zip",
                   let urlStr = asset["browser_download_url"] as? String,
                   let parsed = URL(string: urlStr) {
                    zipURL = parsed
                    break
                }
            }
        }

        return .updateAvailable(ReleaseInfo(version: latestVersion, zipURL: zipURL))
    }

    private func presentUpdateModal(release: ReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Update Perceptor"
        alert.informativeText = "Perceptor \(release.version) is available. Do you want to download and install it now?"
        alert.addButton(withTitle: "Yes")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        queue.async { [weak self] in
            self?.downloadAndInstall(release: release)
        }
    }

    private func downloadAndInstall(release: ReleaseInfo) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("perceptor-update-\(UUID().uuidString)", isDirectory: true)
        let zipPath = tempDir.appendingPathComponent("Perceptor-arm64.zip")
        let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)

        do {
            try fm.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        } catch {
            showInstallError(error.localizedDescription)
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        var downloadError: Error?

        let task = URLSession.shared.downloadTask(with: release.zipURL) { location, response, error in
            defer { semaphore.signal() }
            if let error {
                downloadError = error
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                downloadError = NSError(domain: "PerceptorUpdate", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Download failed with status \(http.statusCode)."
                ])
                return
            }
            guard let location else {
                downloadError = NSError(domain: "PerceptorUpdate", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Downloaded archive was empty."
                ])
                return
            }
            do {
                try fm.moveItem(at: location, to: zipPath)
            } catch {
                downloadError = error
            }
        }
        task.resume()

        guard semaphore.wait(timeout: .now() + 60.0) == .success else {
            task.cancel()
            try? fm.removeItem(at: tempDir)
            showInstallError("Update download timed out.")
            return
        }

        if let downloadError {
            try? fm.removeItem(at: tempDir)
            showInstallError(downloadError.localizedDescription)
            return
        }

        // Unpack archive via ditto
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipPath.path, unpackDir.path]
        do {
            try ditto.run()
            ditto.waitUntilExit()
        } catch {
            try? fm.removeItem(at: tempDir)
            showInstallError(error.localizedDescription)
            return
        }

        let stagedApp = unpackDir.appendingPathComponent("Perceptor.app")
        let stagedBinary = stagedApp.appendingPathComponent("Contents/MacOS/Perceptor")
        guard ditto.terminationStatus == 0, fm.isExecutableFile(atPath: stagedBinary.path) else {
            try? fm.removeItem(at: tempDir)
            showInstallError("Downloaded update archive was invalid.")
            return
        }

        // Determine target install path (currently running .app bundle, or /Applications/Perceptor.app)
        let currentBundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let targetApp: URL
        if currentBundle.pathExtension == "app" {
            targetApp = currentBundle
        } else {
            targetApp = URL(fileURLWithPath: "/Applications/Perceptor.app")
        }

        // Stop engine cleanly and hand off atomic replacement + relaunch to a tiny detached shell script
        DispatchQueue.main.sync {
            self.engine.stop()
            HardwareProbe.resetAllSPUAccelGyro()
        }

        let script = """
        sleep 0.6
        rm -rf "\(targetApp.path)"
        mv "\(stagedApp.path)" "\(targetApp.path)"
        xattr -cr "\(targetApp.path)" 2>/dev/null || true
        rm -rf "\(tempDir.path)"
        open "\(targetApp.path)"
        """

        let swap = Process()
        swap.executableURL = URL(fileURLWithPath: "/bin/sh")
        swap.arguments = ["-c", script]
        do {
            try swap.run()
        } catch {
            try? fm.removeItem(at: tempDir)
            showInstallError(error.localizedDescription)
            return
        }

        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    private func showInstallError(_ message: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Update Failed"
            alert.informativeText = message
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let lhs = normalizeVersion(candidate).split(separator: ".").map { Int($0) ?? 0 }
        let rhs = normalizeVersion(current).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let a = i < lhs.count ? lhs[i] : 0
            let b = i < rhs.count ? rhs[i] : 0
            if a != b {
                return a > b
            }
        }
        return false
    }
}
