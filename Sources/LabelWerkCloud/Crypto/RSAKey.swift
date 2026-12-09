import Foundation
#if canImport(Security)
import Security
#endif

/// Privater RSA-Schlüssel des Cloud-Druckers (2048 Bit).
public protocol RSAPrivateKey: Sendable {
    /// Öffentlicher Schlüssel als SubjectPublicKeyInfo (DER).
    var publicKeySPKI: Data { get }
    /// Signatur RSASSA-PKCS1-v1_5 mit SHA-256 (RS256).
    func signSHA256(_ data: Data) throws -> Data
    /// Privater Schlüssel als PKCS#1 `RSAPrivateKey` (DER) zum Ablegen im Schlüsselbund.
    func exportPKCS1() throws -> Data
}

/// Erzeugt, lädt und prüft RSA-Schlüssel.
public protocol RSAKeyFactory: Sendable {
    func generate2048() throws -> any RSAPrivateKey
    func load(pkcs1: Data) throws -> any RSAPrivateKey
    /// Prüft eine RS256-Signatur mit einem öffentlichen Schlüssel (SPKI).
    func verifySHA256(signature: Data, data: Data, publicKeySPKI: Data) throws -> Bool
}

public enum RSAKeyFactories {
    /// Schlüssel der Plattform: Security.framework auf macOS, sonst das `openssl`-Programm
    /// (nur Entwicklung und Tests unter Linux).
    public static var platformDefault: any RSAKeyFactory {
        #if canImport(Security)
        return SecurityRSAKeyFactory()
        #else
        return OpenSSLRSAKeyFactory()
        #endif
    }
}

#if canImport(Security)

/// RSA mit Security.framework (macOS).
public struct SecurityRSAKeyFactory: RSAKeyFactory {
    public init() {}

    public func generate2048() throws -> any RSAPrivateKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw SecurityRSAKeyFactory.failure("Schlüssel konnte nicht erzeugt werden", error)
        }
        return try SecurityRSAPrivateKey(key: key)
    }

    public func load(pkcs1: Data) throws -> any RSAPrivateKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            throw SecurityRSAKeyFactory.failure("Schlüssel konnte nicht geladen werden", error)
        }
        return try SecurityRSAPrivateKey(key: key)
    }

    public func verifySHA256(signature: Data, data: Data, publicKeySPKI: Data) throws -> Bool {
        let pkcs1 = try RSAKeyEncoding.pkcs1PublicKey(fromSPKI: publicKeySPKI)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            throw SecurityRSAKeyFactory.failure("Öffentlicher Schlüssel ungültig", error)
        }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData,
                                     signature as CFData, nil)
    }

    static func failure(_ message: String, _ error: Unmanaged<CFError>?) -> CloudError {
        if let error {
            let cfError: CFError = error.takeRetainedValue()
            let description = (cfError as Error).localizedDescription
            return .crypto(description.isEmpty ? message : "\(message): \(description)")
        }
        return .crypto(message)
    }
}

/// Privater Schlüssel in Security.framework.
final class SecurityRSAPrivateKey: RSAPrivateKey, @unchecked Sendable {
    private let key: SecKey
    let publicKeySPKI: Data

    init(key: SecKey) throws {
        self.key = key
        guard let publicKey = SecKeyCopyPublicKey(key) else {
            throw CloudError.crypto("Öffentlicher Schlüssel fehlt")
        }
        var error: Unmanaged<CFError>?
        guard let external = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw SecurityRSAKeyFactory.failure("Öffentlicher Schlüssel nicht lesbar", error)
        }
        self.publicKeySPKI = RSAKeyEncoding.spki(fromPKCS1PublicKey: external)
    }

    func signSHA256(_ data: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData,
                                                    &error) as Data? else {
            throw SecurityRSAKeyFactory.failure("Signieren fehlgeschlagen", error)
        }
        return signature
    }

    func exportPKCS1() throws -> Data {
        var error: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw SecurityRSAKeyFactory.failure("Schlüssel nicht exportierbar", error)
        }
        return data
    }
}

#endif

/// RSA über das Programm `openssl` (Linux: Entwicklung, Tests und der nachgebildete Dienst).
///
/// Schlüssel und Daten liegen dabei kurz in einem eigenen temporären Ordner (0700, Dateien 0600),
/// der danach gelöscht wird. Auf macOS verwendet die Brücke immer ``SecurityRSAKeyFactory``.
public struct OpenSSLRSAKeyFactory: RSAKeyFactory {
    public let executable: String

    public init(executable: String? = nil) {
        self.executable = executable ?? OpenSSLRSAKeyFactory.locate() ?? "/usr/bin/openssl"
    }

    /// `openssl` in `$PATH` oder an den üblichen Orten.
    public static func locate() -> String? {
        let fileManager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = "\(directory)/openssl"
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        return ["/usr/bin/openssl", "/usr/local/bin/openssl", "/opt/homebrew/bin/openssl"]
            .first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// `true`, wenn `openssl` vorhanden ist.
    public static var isAvailable: Bool { locate() != nil }

    public func generate2048() throws -> any RSAPrivateKey {
        try OpenSSLWorkspace.with { workspace in
            let output = workspace.file("key.der")
            try workspace.run(executable, ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048",
                                           "-outform", "DER", "-out", output.path])
            let pkcs8 = try Data(contentsOf: output)
            return try OpenSSLRSAPrivateKey(pkcs1: RSAKeyEncoding.pkcs1PrivateKey(fromPKCS8: pkcs8), executable: executable)
        }
    }

    public func load(pkcs1: Data) throws -> any RSAPrivateKey {
        try OpenSSLRSAPrivateKey(pkcs1: pkcs1, executable: executable)
    }

    public func verifySHA256(signature: Data, data: Data, publicKeySPKI: Data) throws -> Bool {
        try OpenSSLWorkspace.with { workspace in
            let key = try workspace.write("pub.pem", Data(RSAKeyEncoding.pem(publicKeySPKI, label: "PUBLIC KEY").utf8))
            let sig = try workspace.write("sig.bin", signature)
            let input = try workspace.write("data.bin", data)
            let status = try workspace.status(executable, ["dgst", "-sha256", "-verify", key.path,
                                                           "-signature", sig.path, input.path])
            return status == 0
        }
    }
}

/// Privater Schlüssel für ``OpenSSLRSAKeyFactory`` (PKCS#1 im Speicher).
struct OpenSSLRSAPrivateKey: RSAPrivateKey {
    let pkcs1: Data
    let executable: String
    let publicKeySPKI: Data

    init(pkcs1: Data, executable: String) throws {
        self.pkcs1 = pkcs1
        self.executable = executable
        self.publicKeySPKI = try RSAKeyEncoding.spki(fromPKCS1PrivateKey: pkcs1)
    }

    func signSHA256(_ data: Data) throws -> Data {
        try OpenSSLWorkspace.with { workspace in
            let key = try workspace.write("key.pem", Data(RSAKeyEncoding.pem(pkcs1, label: "RSA PRIVATE KEY").utf8))
            let input = try workspace.write("data.bin", data)
            let output = workspace.file("sig.bin")
            try workspace.run(executable, ["dgst", "-sha256", "-sign", key.path, "-out", output.path, input.path])
            return try Data(contentsOf: output)
        }
    }

    func exportPKCS1() throws -> Data { pkcs1 }
}

/// Temporärer Arbeitsordner für `openssl` (0700, Dateien 0600, wird immer gelöscht).
struct OpenSSLWorkspace {
    let directory: URL

    static func with<T>(_ body: (OpenSSLWorkspace) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("labelwerk-up-crypto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(OpenSSLWorkspace(directory: directory))
    }

    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func write(_ name: String, _ data: Data) throws -> URL {
        let url = file(name)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CloudError.crypto("Temporäre Datei konnte nicht angelegt werden")
        }
        return url
    }

    func run(_ executable: String, _ arguments: [String]) throws {
        let status = try self.status(executable, arguments)
        guard status == 0 else {
            throw CloudError.crypto("openssl \(arguments.first ?? "") ist fehlgeschlagen (Status \(status))")
        }
    }

    func status(_ executable: String, _ arguments: [String]) throws -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw CloudError.crypto("openssl wurde nicht gefunden")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
