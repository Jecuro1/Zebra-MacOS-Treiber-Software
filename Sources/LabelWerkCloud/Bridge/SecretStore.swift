import Foundation
#if canImport(Security)
import Security
#endif

/// Ablage für den privaten Schlüssel (PKCS#1) und das Gerätezertifikat je Cloud-Drucker
/// (Konten `key.<cloudID>` und `cert.<cloudID>`). Der Gerätetoken liegt nie hier, nur im Speicher.
public protocol SecretStore: Sendable {
    func put(_ data: Data, account: String) throws
    func get(account: String) throws -> Data?
    func delete(account: String) throws
}

/// Dateien unter `secrets/` (Ordner 0700, Dateien 0600) – Linux, Tests und Ausweichlösung auf
/// macOS, falls der System-Schlüsselbund nicht nutzbar ist.
public struct FileSecretStore: SecretStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    func url(_ account: String) throws -> URL {
        let allowed = account.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
        guard !account.isEmpty, allowed, !account.hasPrefix(".") else {
            throw CloudError.storage("Ungültiges Konto „\(account)“.")
        }
        return directory.appendingPathComponent(account)
    }

    public func put(_ data: Data, account: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try AtomicFile.write(data, to: try url(account), permissions: 0o600)
    }

    public func get(account: String) throws -> Data? {
        FileManager.default.contents(atPath: try url(account).path)
    }

    public func delete(account: String) throws {
        let target = try url(account)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }
}

/// Erst `primary`, bei Fehlern `fallback` (System-Schlüsselbund → Dateien).
public struct FallbackSecretStore: SecretStore {
    public let primary: any SecretStore
    public let fallback: any SecretStore

    public init(primary: any SecretStore, fallback: any SecretStore) {
        self.primary = primary
        self.fallback = fallback
    }

    public func put(_ data: Data, account: String) throws {
        do {
            try primary.put(data, account: account)
            try? fallback.delete(account: account)
        } catch {
            try fallback.put(data, account: account)
        }
    }

    public func get(account: String) throws -> Data? {
        if let data = try? primary.get(account: account) { return data }
        return try fallback.get(account: account)
    }

    public func delete(account: String) throws {
        try? primary.delete(account: account)
        try fallback.delete(account: account)
    }
}

public enum SecretStores {
    /// Standardablage: auf macOS der System-Schlüsselbund mit Dateien als Ausweichlösung, sonst Dateien.
    public static func platformDefault(paths: BridgePaths) -> any SecretStore {
        let files = FileSecretStore(directory: paths.secretsDirectory)
        #if os(macOS)
        return FallbackSecretStore(primary: SystemKeychainSecretStore(), fallback: files)
        #else
        return files
        #endif
    }
}

#if os(macOS)

/// Generische Passwörter im System-Schlüsselbund (`/Library/Keychains/System.keychain`, Dienst
/// `com.labelwerk.app.universalprint`) – für einen root-Dienst ohne Benutzersitzung der einzige
/// Schlüsselbund. `SecKeychainOpen` ist veraltet, funktioniert aber.
public struct SystemKeychainSecretStore: SecretStore {
    public let service: String
    public let keychainPath: String

    public init(service: String = BridgePaths.keychainService,
                keychainPath: String = "/Library/Keychains/System.keychain") {
        self.service = service
        self.keychainPath = keychainPath
    }

    private func keychain() throws -> SecKeychain {
        var keychain: SecKeychain?
        let status = SecKeychainOpen(keychainPath, &keychain)
        guard status == errSecSuccess, let keychain else {
            throw CloudError.storage("System-Schlüsselbund nicht verfügbar (\(status)).")
        }
        return keychain
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func put(_ data: Data, account: String) throws {
        let keychain = try keychain()
        try? delete(account: account)
        var query = baseQuery(account)
        query[kSecUseKeychain as String] = keychain
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = "LabelWerk Universal Print (\(account))"
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CloudError.storage("Eintrag konnte nicht im Schlüsselbund gespeichert werden (\(status)).")
        }
    }

    public func get(account: String) throws -> Data? {
        let keychain = try keychain()
        var query = baseQuery(account)
        query[kSecMatchSearchList as String] = [keychain]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw CloudError.storage("Schlüsselbund nicht lesbar (\(status)).")
        }
        return result as? Data
    }

    public func delete(account: String) throws {
        let keychain = try keychain()
        var query = baseQuery(account)
        query[kSecMatchSearchList as String] = [keychain]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CloudError.storage("Eintrag konnte nicht aus dem Schlüsselbund entfernt werden (\(status)).")
        }
    }
}

#endif
