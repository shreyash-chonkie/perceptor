import AppKit
import Darwin
import Foundation
import MachO

private func resolvedCurrentExecutableURL() -> URL? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buffer))
        .standardizedFileURL
        .resolvingSymlinksInPath()
}

// On default macOS case-insensitive APFS, Contents/MacOS/Perceptor and
// Contents/MacOS/perceptor resolve to the same file. If invoked via the
// lowercase `perceptor` name or with a CLI subcommand, exec the lightweight
// CLI helper (Contents/Helpers/perceptor-cli) before initializing AppKit.
private func maybeExecCLI() {
    let args = CommandLine.arguments
    guard let arg0 = args.first else { return }

    let invokedName = URL(fileURLWithPath: arg0).lastPathComponent
    let firstArg = args.count > 1 ? args[1] : nil
    let cliCommands: Set<String> = [
        "setup", "doctor", "check", "enroll", "unenroll",
        "status", "config", "install", "uninstall",
        "help", "--help", "-h",
    ]

    let wantsCLI = (invokedName == "perceptor") || (firstArg.map { cliCommands.contains($0) } ?? false)
    guard wantsCLI else { return }

    let fm = FileManager.default
    var helperCandidates: [String] = []
    if let realExec = resolvedCurrentExecutableURL() {
        helperCandidates.append(
            realExec.deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers/perceptor-cli").path
        )
    }
    let arg0Exec = URL(fileURLWithPath: arg0).standardizedFileURL.resolvingSymlinksInPath()
    helperCandidates.append(
        arg0Exec.deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Helpers/perceptor-cli").path
    )
    helperCandidates.append(
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/perceptor-cli").path
    )

    guard let cliPath = helperCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
        fputs("perceptor CLI helper not found inside bundle.\n", stderr)
        exit(1)
    }

    var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
    cArgs.append(nil)
    execv(cliPath, &cArgs)
    perror("execv(perceptor-cli)")
    exit(1)
}

maybeExecCLI()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
