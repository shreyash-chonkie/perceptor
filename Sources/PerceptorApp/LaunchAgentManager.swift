import Foundation
import MachO

enum LaunchAgentManager {
    static let label = "com.shreyash.perceptor"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func resolveAppExecutablePath() -> String {
        let fm = FileManager.default
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buf, &size) == 0 {
                let realPath = URL(fileURLWithPath: String(cString: buf))
                    .standardizedFileURL
                    .resolvingSymlinksInPath().path
                if realPath.contains(".app/Contents/MacOS/"), fm.isExecutableFile(atPath: realPath) {
                    return realPath
                }
            }
        }
        if let bundleExec = Bundle.main.executablePath,
           bundleExec.contains(".app/Contents/MacOS/"),
           fm.isExecutableFile(atPath: bundleExec) {
            return bundleExec
        }
        let candidates = [
            "/Applications/Perceptor.app/Contents/MacOS/Perceptor",
            fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Perceptor.app/Contents/MacOS/Perceptor").path,
            Bundle.main.executablePath ?? "/Applications/Perceptor.app/Contents/MacOS/Perceptor",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return candidates[0]
    }

    static func installAndLoad(executablePath: String? = nil) throws {
        let execPath = executablePath ?? resolveAppExecutablePath()
        let fm = FileManager.default
        let agentsDir = plistURL.deletingLastPathComponent()
        try fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        let logDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Perceptor", isDirectory: true)
        try fm.createDirectory(at: logDir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": [
                "SuccessfulExit": false,
            ],
            "ProcessType": "Background",
            "StandardOutPath": logDir.appendingPathComponent("perceptor.out.log").path,
            "StandardErrorPath": logDir.appendingPathComponent("perceptor.err.log").path,
        ]

        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(to: plistURL, options: .atomic)

        let uid = getuid()
        _ = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        let status = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
        if status != 0 {
            _ = runLaunchctl(["load", "-w", plistURL.path])
        }
    }

    static func uninstall() throws {
        let uid = getuid()
        let status = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        if status != 0, FileManager.default.fileExists(atPath: plistURL.path) {
            _ = runLaunchctl(["unload", "-w", plistURL.path])
        }
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
