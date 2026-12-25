import Foundation
import Darwin

public enum KeychainError: Error, LocalizedError, Equatable {
    case encodingFailed
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode owner profile."
        case .ioFailed(let message):
            return "Owner profile storage error: \(message)"
        }
    }
}

/// Local-only `0600` file store for the 768-dim owner FeaturePrint vectors.
/// Keeps the `KeychainStore` API name for compatibility while avoiding macOS `login.keychain-db`
/// ACL / `SecurityAgent` password prompts across ad-hoc signed helper binaries.
public enum KeychainStore {
    public static let service = "com.shreyash.perceptor.owner"
    public static let account = "default"

    public static let defaultProfileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Perceptor", isDirectory: true)
            .appendingPathComponent("owner-profile.json", isDirectory: false)
    }()

    private static let lock = NSLock()
    private static var _testFileOverrideURL: URL?

    /// Optional local file override strictly intended for unit tests so tests never modify user data.
    public static var testFileOverrideURL: URL? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _testFileOverrideURL
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _testFileOverrideURL = newValue
        }
    }

    private static var activeProfileURL: URL {
        return testFileOverrideURL ?? defaultProfileURL
    }

    public static func saveOwnerProfile(_ profile: OwnerProfile) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(profile) else {
            throw KeychainError.encodingFailed
        }

        let targetURL = activeProfileURL
        let dirURL = targetURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(dirURL.path, 0o700)

        // Write atomically via a private temp file created directly with mode 0600 (rw-------)
        // so the file never exists even briefly with looser permissions.
        let tempURL = dirURL.appendingPathComponent(".owner-profile.\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else {
            let err = String(cString: strerror(errno))
            throw KeychainError.ioFailed("Failed to create temporary profile file: \(err)")
        }

        var writeError: Error?
        _ = fchmod(fd, 0o600)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuf.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = String(cString: strerror(errno))
                    writeError = KeychainError.ioFailed("Failed to write owner profile: \(err)")
                    break
                }
                totalWritten += written
            }
        }

        let fsyncRes = fsync(fd)
        let closeRes = close(fd)

        if let writeError = writeError {
            _ = unlink(tempURL.path)
            throw writeError
        }
        if fsyncRes != 0 || closeRes != 0 {
            let err = String(cString: strerror(errno))
            _ = unlink(tempURL.path)
            throw KeychainError.ioFailed("Failed to flush owner profile: \(err)")
        }

        guard rename(tempURL.path, targetURL.path) == 0 else {
            let err = String(cString: strerror(errno))
            _ = unlink(tempURL.path)
            throw KeychainError.ioFailed("Failed to atomically move owner profile into place: \(err)")
        }

        _ = chmod(targetURL.path, 0o600)
    }

    public static func loadOwnerProfile() -> OwnerProfile? {
        let url = activeProfileURL
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }

        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let profile = try? isoDecoder.decode(OwnerProfile.self, from: data) {
            return profile
        }
        return try? JSONDecoder().decode(OwnerProfile.self, from: data)
    }

    public static func deleteOwnerProfile() throws {
        let url = activeProfileURL
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public static func hasOwnerProfile() -> Bool {
        return FileManager.default.fileExists(atPath: activeProfileURL.path)
    }
}
