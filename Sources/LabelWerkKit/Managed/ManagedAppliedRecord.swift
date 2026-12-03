import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Protokoll des letzten `lwctl managed apply` (`/Library/Application Support/LabelWerk/Managed/applied.json`,
/// root:wheel 0644): Quelle der Wahrheit für die Warteschlangennamen verwalteter Drucker. Die App liest
/// es (Stand der Warteschlangen, Namen) und fällt sonst auf ``ManagedIdentity`` zurück.
public struct ManagedAppliedRecord: Codable, Equatable, Sendable {
    /// Aktuelle Schemaversion der Datei.
    public static let currentSchema = 1
    /// Standardordner.
    public static let defaultDirectory = "/Library/Application Support/LabelWerk/Managed"
    public static let fileName = "applied.json"
    /// Standardpfad der Datei.
    public static var defaultURL: URL {
        URL(fileURLWithPath: defaultDirectory, isDirectory: true).appendingPathComponent(fileName)
    }

    /// Eine Warteschlange eines verwalteten Druckers bzw. Etikettentyps.
    public struct Queue: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable {
            case ok, failed
        }

        /// `Printers[].ID`.
        public var printerID: String
        /// `LabelTypes[].ID` (`nil` = Warteschlange des Druckers).
        public var labelTypeID: String?
        public var queueName: String
        /// Fingerabdruck der angewendeten Einstellungen (``ManagedQueueTarget/fingerprint``).
        public var fingerprint: String
        /// Fingerabdruck von Beschreibung, Standort, Gerät, Modell, Auflösung und Sprache
        /// (``ManagedQueueTarget/identityFingerprint``; Erweiterung des Entwurfs).
        public var identity: String?
        /// `true`, wenn `lwctl managed` die Warteschlange angelegt hat (nur solche werden entfernt);
        /// `false` bei einer übernommenen, schon vorhandenen Warteschlange.
        public var createdByManaged: Bool
        public var status: Status
        public var message: String?

        public init(printerID: String, labelTypeID: String? = nil, queueName: String, fingerprint: String,
                    identity: String? = nil, createdByManaged: Bool, status: Status = .ok, message: String? = nil) {
            self.printerID = printerID
            self.labelTypeID = labelTypeID
            self.queueName = queueName
            self.fingerprint = fingerprint
            self.identity = identity
            self.createdByManaged = createdByManaged
            self.status = status
            self.message = message
        }

        private enum CodingKeys: String, CodingKey {
            case printerID, labelTypeID, queueName, fingerprint, identity, createdByManaged, status, message
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            printerID = try c.decode(String.self, forKey: .printerID)
            labelTypeID = try c.decodeIfPresent(String.self, forKey: .labelTypeID)
            queueName = try c.decode(String.self, forKey: .queueName)
            fingerprint = (try? c.decodeIfPresent(String.self, forKey: .fingerprint)) ?? ""
            identity = try? c.decodeIfPresent(String.self, forKey: .identity)
            createdByManaged = (try? c.decodeIfPresent(Bool.self, forKey: .createdByManaged)) ?? false
            status = (try? c.decodeIfPresent(Status.self, forKey: .status)) ?? .failed
            message = try? c.decodeIfPresent(String.self, forKey: .message)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(printerID, forKey: .printerID)
            try c.encode(labelTypeID, forKey: .labelTypeID)   // null für die Druckerwarteschlange
            try c.encode(queueName, forKey: .queueName)
            try c.encode(fingerprint, forKey: .fingerprint)
            try c.encodeIfPresent(identity, forKey: .identity)
            try c.encode(createdByManaged, forKey: .createdByManaged)
            try c.encode(status, forKey: .status)
            try c.encodeIfPresent(message, forKey: .message)
        }

        /// Gehört der Eintrag zu diesem Drucker/Etikettentyp (Kennungen ohne Groß-/Kleinschreibung)?
        public func belongs(toPrinter printer: String, labelType: String?) -> Bool {
            guard printerID.caseInsensitiveCompare(printer) == .orderedSame else { return false }
            switch (labelTypeID, labelType) {
            case (nil, nil): return true
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            default: return false
            }
        }
    }

    public var schema: Int
    /// `ConfigurationRevision` der angewendeten Konfiguration.
    public var revision: String
    public var appliedAt: Date
    public var lwctlVersion: String
    public var queues: [Queue]

    public init(schema: Int = ManagedAppliedRecord.currentSchema, revision: String = "", appliedAt: Date = Date(),
                lwctlVersion: String = LabelWerkKitInfo.version, queues: [Queue] = []) {
        self.schema = schema
        self.revision = revision
        self.appliedAt = appliedAt
        self.lwctlVersion = lwctlVersion
        self.queues = queues
    }

    /// Eintrag eines Druckers (`labelTypeID == nil`) bzw. Etikettentyps.
    public func entry(printerID: String, labelTypeID: String?) -> Queue? {
        queues.first { $0.belongs(toPrinter: printerID, labelType: labelTypeID) }
    }

    /// Eintrag einer Warteschlange (ohne Groß-/Kleinschreibung).
    public func entry(queueName: String) -> Queue? {
        queues.first { $0.queueName.caseInsensitiveCompare(queueName) == .orderedSame }
    }

    // MARK: - Datei

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Liest die Datei; `nil`, wenn es sie nicht gibt. Wirft bei unlesbarem Inhalt.
    public static func load(from url: URL = defaultURL) throws -> ManagedAppliedRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decoder().decode(ManagedAppliedRecord.self, from: data)
    }

    /// Schreibt die Datei atomar (temporäre Datei im selben Ordner, dann Umbenennen), Rechte 0644;
    /// legt den Ordner (0755) bei Bedarf an.
    public func write(to url: URL = ManagedAppliedRecord.defaultURL) throws {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o755])
        }
        var data = try Self.encoder().encode(self)
        data.append(0x0A)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        try data.write(to: temporary)
        try? fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: temporary.path)
        if rename(temporary.path, url.path) != 0 {
            let code = errno
            try? fileManager.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: url.path,
                NSLocalizedDescriptionKey: "„\(url.path)“ konnte nicht geschrieben werden (\(String(cString: strerror(code)))).",
            ])
        }
    }
}
