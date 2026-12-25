import Foundation
import Security

public enum KeychainError: Error, LocalizedError, Equatable {
    case encodingFailed
    case osStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode owner profile."
        case .osStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))."
        }
    }
}

public enum KeychainStore {
    public static let service = "com.shreyash.perceptor.owner"
    public static let account = "default"

    private static let lock = NSLock()
    private static var _testFileOverrideURL: URL?

    /// Optional local file override strictly intended for unit tests so tests never modify the user's Keychain.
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

    public static func saveOwnerProfile(_ profile: OwnerProfile) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(profile) else {
            throw KeychainError.encodingFailed
        }

        if let fileURL = testFileOverrideURL {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            return
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]

        // Delete any existing item first to avoid stale attributes or duplicate errors.
        let deleteStatus = SecItemDelete(baseQuery as CFDictionary)
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            throw KeychainError.osStatus(deleteStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addQuery[kSecAttrLabel as String] = "Perceptor Owner Profile"

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.osStatus(addStatus)
        }
    }

    public static func loadOwnerProfile() -> OwnerProfile? {
        let data: Data
        if let fileURL = testFileOverrideURL {
            guard let fileData = try? Data(contentsOf: fileURL) else {
                return nil
            }
            data = fileData
        } else {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                kSecReturnData as String: kCFBooleanTrue as Any,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]

            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let itemData = result as? Data else {
                return nil
            }
            data = itemData
        }

        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let profile = try? isoDecoder.decode(OwnerProfile.self, from: data) {
            return profile
        }
        return try? JSONDecoder().decode(OwnerProfile.self, from: data)
    }

    public static func deleteOwnerProfile() throws {
        if let fileURL = testFileOverrideURL {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.osStatus(status)
        }
    }

    public static func hasOwnerProfile() -> Bool {
        if let fileURL = testFileOverrideURL {
            return FileManager.default.fileExists(atPath: fileURL.path)
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanFalse as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }
}
