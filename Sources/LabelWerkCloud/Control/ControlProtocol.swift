import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Steuerung der Universal-Print-Brücke zwischen App und Dienst über Dateien (Entwurf §B5):
//
// * App (Administrator) → `requests/<uuid>.json` (``BridgeRequest``), atomar geschrieben
//   (`.tmp` → umbenennen). Der Dienst löscht die Anfrage, wenn sie erledigt ist.
// * Dienst → `status.json` (``BridgeStatus``), höchstens alle 2 s und bei Änderungen neu geschrieben.
//
// Diese Typen teilen sich App (Chunk 4) und `labelwerk-up`; Änderungen nur additiv.

/// Pfade der Brücke.
///
/// Statische Eigenschaften gelten für den Standardordner; Instanzen erlauben einen anderen
/// Zustandsordner (`labelwerk-up --state-dir`, Tests).
public struct BridgePaths: Sendable, Equatable {

    /// `/Library/Application Support/LabelWerk/UniversalPrint` (root:admin 0750).
    public static let defaultRoot = URL(fileURLWithPath: "/Library/Application Support/LabelWerk/UniversalPrint",
                                        isDirectory: true)
    public static let standard = BridgePaths(root: defaultRoot)

    /// Standardordner (wie ``defaultRoot``).
    public static var root: URL { standard.root }
    /// `requests/` im Standardordner (root:admin 0770).
    public static var requestsDirectory: URL { standard.requestsDirectory }
    /// `status.json` im Standardordner (root:admin 0640).
    public static var statusFile: URL { standard.statusFile }

    /// Pfad des Programms im App-Bundle.
    public static let helperRelativePath = "Contents/Helpers/labelwerk-up"
    /// `/Applications/LabelWerk.app/Contents/Helpers/labelwerk-up`.
    public static let installedExecutable = "/Applications/LabelWerk.app/Contents/Helpers/labelwerk-up"
    /// Label des LaunchDaemons.
    public static let launchDaemonLabel = "com.labelwerk.app.upbridge"
    /// Property-Liste des LaunchDaemons.
    public static let launchDaemonPlist = "/Library/LaunchDaemons/com.labelwerk.app.upbridge.plist"
    /// Protokoll des Dienstes.
    public static let logFile = "/Library/Logs/LabelWerk/upbridge.log"
    /// Schlüsselbund-Dienst für Schlüssel und Zertifikate.
    public static let keychainService = "com.labelwerk.app.universalprint"

    public var root: URL

    public init(root: URL) {
        self.root = root
    }

    public var requestsDirectory: URL { root.appendingPathComponent("requests", isDirectory: true) }
    public var statusFile: URL { root.appendingPathComponent("status.json") }
    public var bridgeFile: URL { root.appendingPathComponent("bridge.json") }
    public var jobsFile: URL { root.appendingPathComponent("jobs.json") }
    public var spoolDirectory: URL { root.appendingPathComponent("spool", isDirectory: true) }
    public var secretsDirectory: URL { root.appendingPathComponent("secrets", isDirectory: true) }
}

/// Zustand des Dienstes (`status.json`).
public struct BridgeStatus: Codable, Equatable, Sendable {

    public enum DaemonState: String, Codable, Sendable {
        case running, disabled, misconfigured, error
    }

    public enum PrinterState: String, Codable, Sendable {
        case registering, waitingForAdmin, active, tokenError, needsReregistration, offline
        /// Registriert, aber nicht veröffentlicht (pausiert).
        case paused
    }

    public enum RequestState: String, Codable, Sendable {
        case pending, running, done, failed
    }

    public struct Printer: Codable, Equatable, Sendable {
        public var queue: String
        public var displayName: String
        public var cloudDeviceID: String?
        public var published: Bool
        public var state: PrinterState
        public var userCode: String?
        public var verificationURI: String?
        public var codeExpiresAt: Date?
        public var lastPoll: Date?
        public var lastJob: Date?
        public var certNotAfter: Date?
        public var message: String?

        public init(queue: String, displayName: String, cloudDeviceID: String? = nil, published: Bool = false,
                    state: PrinterState, userCode: String? = nil, verificationURI: String? = nil,
                    codeExpiresAt: Date? = nil, lastPoll: Date? = nil, lastJob: Date? = nil,
                    certNotAfter: Date? = nil, message: String? = nil) {
            self.queue = queue
            self.displayName = displayName
            self.cloudDeviceID = cloudDeviceID
            self.published = published
            self.state = state
            self.userCode = userCode
            self.verificationURI = verificationURI
            self.codeExpiresAt = codeExpiresAt
            self.lastPoll = lastPoll
            self.lastJob = lastJob
            self.certNotAfter = certNotAfter
            self.message = message
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            queue = try container.decode(String.self, forKey: .queue)
            displayName = (try? container.decode(String.self, forKey: .displayName)) ?? queue
            cloudDeviceID = try? container.decodeIfPresent(String.self, forKey: .cloudDeviceID)
            published = (try? container.decode(Bool.self, forKey: .published)) ?? false
            state = (try? container.decode(PrinterState.self, forKey: .state)) ?? .offline
            userCode = try? container.decodeIfPresent(String.self, forKey: .userCode)
            verificationURI = try? container.decodeIfPresent(String.self, forKey: .verificationURI)
            codeExpiresAt = try? container.decodeIfPresent(Date.self, forKey: .codeExpiresAt)
            lastPoll = try? container.decodeIfPresent(Date.self, forKey: .lastPoll)
            lastJob = try? container.decodeIfPresent(Date.self, forKey: .lastJob)
            certNotAfter = try? container.decodeIfPresent(Date.self, forKey: .certNotAfter)
            message = try? container.decodeIfPresent(String.self, forKey: .message)
        }
    }

    /// Zustand eines Auftrags, wie die App ihn zeigt.
    public enum JobState: String, Codable, Sendable {
        /// Abgerufen, noch nicht an CUPS übergeben.
        case received
        /// In der LabelWerk-Warteschlange (wartet oder druckt).
        case printing
        /// Angehalten (z. B. Papier oder Farbband leer – siehe `reasons`).
        case stopped
        case completed
        case canceled
        case aborted

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = JobState(rawValue: raw) ?? .printing
        }
    }

    public struct Job: Codable, Equatable, Sendable {
        public var id: String
        public var queue: String
        public var title: String
        public var user: String
        public var copies: Int
        public var received: Date
        public var state: JobState
        /// Gründe (`media-empty`, `marker-supply-empty`, `cover-open` …).
        public var reasons: [String]
        public var message: String?

        public init(id: String, queue: String, title: String, user: String, copies: Int, received: Date,
                    state: JobState, reasons: [String] = [], message: String? = nil) {
            self.id = id
            self.queue = queue
            self.title = title
            self.user = user
            self.copies = copies
            self.received = received
            self.state = state
            self.reasons = reasons
            self.message = message
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            queue = (try? container.decode(String.self, forKey: .queue)) ?? ""
            title = (try? container.decode(String.self, forKey: .title)) ?? ""
            user = (try? container.decode(String.self, forKey: .user)) ?? ""
            copies = (try? container.decode(Int.self, forKey: .copies)) ?? 1
            received = (try? container.decode(Date.self, forKey: .received)) ?? Date(timeIntervalSince1970: 0)
            state = (try? container.decode(JobState.self, forKey: .state)) ?? .printing
            reasons = (try? container.decode([String].self, forKey: .reasons)) ?? []
            message = try? container.decodeIfPresent(String.self, forKey: .message)
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public var id: String
        public var state: RequestState
        public var message: String?

        public init(id: String, state: RequestState, message: String? = nil) {
            self.id = id
            self.state = state
            self.message = message
        }
    }

    public static let currentSchema = 1

    public var schema: Int
    public var daemonVersion: String
    public var pid: Int32
    public var updatedAt: Date
    public var state: DaemonState
    public var message: String?
    public var tenant: String?
    public var clientID: String?
    /// Einstellungen stammen aus der Intune-Konfiguration (`UniversalPrint`).
    public var managed: Bool
    public var printers: [Printer]
    /// Letzte 50 Aufträge, neueste zuerst.
    public var jobs: [Job]
    public var requests: [Request]

    public init(schema: Int = BridgeStatus.currentSchema, daemonVersion: String, pid: Int32, updatedAt: Date,
                state: DaemonState, message: String? = nil, tenant: String? = nil, clientID: String? = nil,
                managed: Bool = false, printers: [Printer] = [], jobs: [Job] = [], requests: [Request] = []) {
        self.schema = schema
        self.daemonVersion = daemonVersion
        self.pid = pid
        self.updatedAt = updatedAt
        self.state = state
        self.message = message
        self.tenant = tenant
        self.clientID = clientID
        self.managed = managed
        self.printers = printers
        self.jobs = jobs
        self.requests = requests
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = (try? container.decode(Int.self, forKey: .schema)) ?? 1
        daemonVersion = (try? container.decode(String.self, forKey: .daemonVersion)) ?? ""
        pid = (try? container.decode(Int32.self, forKey: .pid)) ?? 0
        updatedAt = (try? container.decode(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
        state = (try? container.decode(DaemonState.self, forKey: .state)) ?? .error
        message = try? container.decodeIfPresent(String.self, forKey: .message)
        tenant = try? container.decodeIfPresent(String.self, forKey: .tenant)
        clientID = try? container.decodeIfPresent(String.self, forKey: .clientID)
        managed = (try? container.decode(Bool.self, forKey: .managed)) ?? false
        printers = (try? container.decode([Printer].self, forKey: .printers)) ?? []
        jobs = (try? container.decode([Job].self, forKey: .jobs)) ?? []
        requests = (try? container.decode([Request].self, forKey: .requests)) ?? []
    }

    /// Liest `status.json`.
    public static func load(from url: URL = BridgePaths.statusFile) throws -> BridgeStatus {
        try ControlCoding.decoder().decode(BridgeStatus.self, from: Data(contentsOf: url))
    }

    /// JSON (sortierte Schlüssel, ISO-8601-Zeiten).
    public func encoded() throws -> Data {
        try ControlCoding.encoder().encode(self)
    }

    /// Ist der Stand älter als `seconds` (Dienst läuft vermutlich nicht)?
    public func isStale(now: Date = Date(), seconds: TimeInterval = 30) -> Bool {
        now.timeIntervalSince(updatedAt) > seconds
    }
}

/// Anfrage der App an den Dienst (`requests/<uuid>.json`).
public struct BridgeRequest: Codable, Equatable, Sendable {

    public enum Action: String, Codable, Sendable {
        case register, publish, unpublish, unregister, refreshCapabilities
        /// Einstellungen speichern (Mandant, Client-ID …); abgelehnt, wenn sie verwaltet sind.
        case configure
    }

    public var id: String
    public var created: Date
    public var action: Action
    public var queue: String?
    public var name: String?
    // Nur für `configure`:
    public var tenant: String?
    public var clientID: String?
    public var redirectURI: String?
    public var pollInterval: Double?

    public init(id: String = UUID().uuidString.lowercased(), created: Date = Date(), action: Action,
                queue: String? = nil, name: String? = nil, tenant: String? = nil, clientID: String? = nil,
                redirectURI: String? = nil, pollInterval: Double? = nil) {
        self.id = id
        self.created = created
        self.action = action
        self.queue = queue
        self.name = name
        self.tenant = tenant
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.pollInterval = pollInterval
    }

    /// Schreibt die Anfrage atomar nach `requests/<id>.json` (für die App).
    @discardableResult
    public func submit(to paths: BridgePaths = .standard) throws -> URL {
        let target = paths.requestsDirectory.appendingPathComponent("\(BridgeRequest.safeFileName(id)).json")
        try AtomicFile.write(try ControlCoding.encoder().encode(self), to: target, permissions: 0o660)
        return target
    }

    /// Dateiname ohne Pfadtrenner.
    static func safeFileName(_ id: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(String.UnicodeScalarView(id.unicodeScalars.filter { allowed.contains($0) }))
        return cleaned.isEmpty ? UUID().uuidString.lowercased() : String(cleaned.prefix(64))
    }
}

/// JSON-Kodierung der Steuerdateien.
public enum ControlCoding {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Atomares Schreiben: temporäre Datei im Zielordner, Rechte setzen, umbenennen.
public enum AtomicFile {
    public static func write(_ data: Data, to url: URL, permissions: Int) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fileManager = FileManager.default
        guard fileManager.createFile(atPath: temporary.path, contents: data,
                                     attributes: [.posixPermissions: permissions]) else {
            throw CloudError.storage("„\(url.path)“ konnte nicht geschrieben werden.")
        }
        do {
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
            if rename(temporary.path, url.path) != 0 {
                throw CloudError.storage("„\(url.path)“ konnte nicht ersetzt werden.")
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }
}
