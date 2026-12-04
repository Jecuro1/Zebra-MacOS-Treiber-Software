import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Eine registrierte Warteschlange (in `bridge.json`, ohne Geheimnisse).
public struct BridgeRegistration: Codable, Equatable, Sendable {
    public var queueName: String
    public var displayName: String
    public var cloudDeviceID: String
    /// Bei der Registrierung erzeugte Geräte-ID (immer neu).
    public var deviceID: String
    public var printServiceURL: String
    public var notificationURL: String?
    public var mcpResourceID: String
    public var deviceTokenURL: String
    /// Client-ID für den Gerätetoken (vom Dienst geliefert oder die der App-Registrierung).
    public var clientID: String
    public var redirectURI: String
    public var certNotAfter: Date?
    public var registeredAt: Date
    /// Wird bedient (veröffentlicht) bzw. pausiert.
    public var published: Bool

    public init(queueName: String, displayName: String, cloudDeviceID: String, deviceID: String,
                printServiceURL: String, notificationURL: String?, mcpResourceID: String, deviceTokenURL: String,
                clientID: String, redirectURI: String, certNotAfter: Date?, registeredAt: Date, published: Bool) {
        self.queueName = queueName
        self.displayName = displayName
        self.cloudDeviceID = cloudDeviceID
        self.deviceID = deviceID
        self.printServiceURL = printServiceURL
        self.notificationURL = notificationURL
        self.mcpResourceID = mcpResourceID
        self.deviceTokenURL = deviceTokenURL
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.certNotAfter = certNotAfter
        self.registeredAt = registeredAt
        self.published = published
    }

    /// Konten im Geheimnisspeicher.
    public var keyAccount: String { "key.\(cloudDeviceID)" }
    public var certificateAccount: String { "cert.\(cloudDeviceID)" }

    public var infraTarget: INFRATarget? {
        URL(string: printServiceURL).flatMap { INFRATarget(printServiceURL: $0, cloudDeviceID: cloudDeviceID) }
    }
}

/// Inhalt von `bridge.json`.
public struct BridgeFile: Codable, Equatable, Sendable {
    public var schema: Int
    public var configuration: BridgeConfiguration?
    public var registrations: [BridgeRegistration]

    public init(schema: Int = 1, configuration: BridgeConfiguration? = nil, registrations: [BridgeRegistration] = []) {
        self.schema = schema
        self.configuration = configuration
        self.registrations = registrations
    }

    public func registration(queue: String) -> BridgeRegistration? {
        registrations.first { $0.queueName == queue }
    }
}

/// Fortschritt eines Cloud-Auftrags (`jobs.json`).
public enum BridgeJobPhase: String, Codable, Sendable {
    /// Fetch-Job erledigt, noch nicht bestätigt.
    case fetched
    /// Acknowledge-Job gesendet, Dokument noch nicht an CUPS übergeben.
    case acknowledged
    /// An CUPS übergeben (`localJobID`), wird überwacht.
    case submitted
    /// Endzustand gemeldet (oder in der Cloud abgebrochen).
    case finished

    /// Nie erneut drucken.
    public var isPrintedOrFinal: Bool { self == .submitted || self == .finished }
}

/// Ein Cloud-Auftrag.
public struct BridgeJobRecord: Codable, Equatable, Sendable {
    public var cloudDeviceID: String
    public var jobID: Int32
    public var queue: String
    public var title: String
    public var user: String
    public var copies: Int
    public var documentFormat: String?
    public var phase: BridgeJobPhase
    public var localJobID: String?
    /// Zuletzt an Universal Print gemeldeter Zustand und Gründe.
    public var reportedState: Int32?
    public var reportedReasons: [String]
    public var received: Date
    public var updated: Date
    public var message: String?
    /// Fehlgeschlagene Versuche, das Dokument abzurufen (nach dem zweiten: abgebrochen).
    public var fetchAttempts: Int?

    public init(cloudDeviceID: String, jobID: Int32, queue: String, title: String, user: String, copies: Int,
                documentFormat: String?, phase: BridgeJobPhase, localJobID: String? = nil, reportedState: Int32? = nil,
                reportedReasons: [String] = [], received: Date, updated: Date, message: String? = nil) {
        self.cloudDeviceID = cloudDeviceID
        self.jobID = jobID
        self.queue = queue
        self.title = title
        self.user = user
        self.copies = copies
        self.documentFormat = documentFormat
        self.phase = phase
        self.localJobID = localJobID
        self.reportedState = reportedState
        self.reportedReasons = reportedReasons
        self.received = received
        self.updated = updated
        self.message = message
    }

    public var key: String { "\(cloudDeviceID)#\(jobID)" }

    /// Darstellung für `status.json`.
    public var statusJob: BridgeStatus.Job {
        let state: BridgeStatus.JobState
        switch (phase, reportedState.flatMap { IPPJobState(rawValue: $0) }) {
        case (.fetched, _), (.acknowledged, _): state = .received
        case (_, .some(.completed)): state = .completed
        case (_, .some(.canceled)): state = .canceled
        case (_, .some(.aborted)): state = .aborted
        case (_, .some(.processingStopped)): state = .stopped
        default: state = .printing
        }
        return BridgeStatus.Job(id: "\(jobID)", queue: queue, title: title, user: user, copies: copies,
                                received: received, state: state, reasons: reportedReasons.filter { $0 != "none" },
                                message: message)
    }
}

/// Inhalt von `jobs.json`.
public struct BridgeJobsFile: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var jobs: [BridgeJobRecord] = []

    public init(jobs: [BridgeJobRecord] = []) {
        self.jobs = jobs
    }
}

/// Dateien der Brücke unter ``BridgePaths/root``: `bridge.json` und `jobs.json` (0640),
/// `status.json` (0640), `requests/` (0770), `spool/` (0700), `secrets/` (0700). Als root gehören
/// Ordner und Dateien root:admin (nur macOS; die Gruppe `admin` fehlt unter Linux).
public final class BridgeStore: @unchecked Sendable {
    public let paths: BridgePaths
    private let lock = NSLock()
    /// So viele abgeschlossene Aufträge bleiben in `jobs.json`.
    public static let retainedJobs = 200

    public init(paths: BridgePaths) {
        self.paths = paths
    }

    /// Legt die Ordner mit ihren Rechten an (idempotent).
    public func prepareDirectories() throws {
        try makeDirectory(paths.root, permissions: 0o750)
        try makeDirectory(paths.requestsDirectory, permissions: 0o770)
        try makeDirectory(paths.spoolDirectory, permissions: 0o700, adminGroup: false)
    }

    func makeDirectory(_ url: URL, permissions: Int, adminGroup: Bool = true) throws {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: permissions])
            try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        } catch {
            throw CloudError.storage("Ordner „\(url.path)“ konnte nicht angelegt werden (\(error.localizedDescription)).")
        }
        if adminGroup { BridgeStore.applyAdminGroup(url.path) }
    }

    /// root:admin, wenn als root unter macOS ausgeführt.
    static func applyAdminGroup(_ path: String) {
        #if os(macOS)
        guard geteuid() == 0, let group = getgrnam("admin") else { return }
        _ = chown(path, 0, group.pointee.gr_gid)
        #endif
    }

    // MARK: bridge.json

    public func loadBridge() throws -> BridgeFile {
        lock.lock()
        defer { lock.unlock() }
        return try unlockedLoadBridge()
    }

    private func unlockedLoadBridge() throws -> BridgeFile {
        guard let data = FileManager.default.contents(atPath: paths.bridgeFile.path) else { return BridgeFile() }
        do {
            return try ControlCoding.decoder().decode(BridgeFile.self, from: data)
        } catch {
            throw CloudError.storage("„\(paths.bridgeFile.path)“ ist beschädigt (\(error.localizedDescription)).")
        }
    }

    public func saveBridge(_ file: BridgeFile) throws {
        lock.lock()
        defer { lock.unlock() }
        try write(try ControlCoding.encoder().encode(file), to: paths.bridgeFile, permissions: 0o640)
    }

    /// Ändert `bridge.json` unter der Sperre.
    @discardableResult
    public func updateBridge(_ change: (inout BridgeFile) throws -> Void) throws -> BridgeFile {
        lock.lock()
        defer { lock.unlock() }
        var file = try unlockedLoadBridge()
        try change(&file)
        try write(try ControlCoding.encoder().encode(file), to: paths.bridgeFile, permissions: 0o640)
        return file
    }

    // MARK: jobs.json

    public func loadJobs() -> BridgeJobsFile {
        lock.lock()
        defer { lock.unlock() }
        guard let data = FileManager.default.contents(atPath: paths.jobsFile.path),
              let file = try? ControlCoding.decoder().decode(BridgeJobsFile.self, from: data) else {
            return BridgeJobsFile()
        }
        return file
    }

    public func saveJobs(_ file: BridgeJobsFile) throws {
        var trimmed = file
        let open = trimmed.jobs.filter { $0.phase != .finished }
        let finished = trimmed.jobs.filter { $0.phase == .finished }.sorted { $0.updated > $1.updated }
            .prefix(BridgeStore.retainedJobs)
        trimmed.jobs = (open + finished).sorted { $0.received < $1.received }
        lock.lock()
        defer { lock.unlock() }
        try write(try ControlCoding.encoder().encode(trimmed), to: paths.jobsFile, permissions: 0o640)
    }

    // MARK: status.json

    public func writeStatus(_ status: BridgeStatus) throws {
        lock.lock()
        defer { lock.unlock() }
        try write(try status.encoded(), to: paths.statusFile, permissions: 0o640)
    }

    public func loadStatus() -> BridgeStatus? {
        try? BridgeStatus.load(from: paths.statusFile)
    }

    // MARK: requests/

    /// Offene Anfragen, älteste zuerst. Unlesbare Dateien kommen als Fehler mit ihrer ID zurück.
    public func pendingRequests() -> [(url: URL, request: BridgeRequest?)] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: paths.requestsDirectory.path) else { return [] }
        var result: [(url: URL, request: BridgeRequest?, created: Date)] = []
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            let url = paths.requestsDirectory.appendingPathComponent(name)
            let request = fileManager.contents(atPath: url.path)
                .flatMap { try? ControlCoding.decoder().decode(BridgeRequest.self, from: $0) }
            result.append((url, request, request?.created ?? .distantPast))
        }
        return result.sorted { $0.created < $1.created }.map { ($0.url, $0.request) }
    }

    public func removeRequest(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Spool

    /// Spool-Datei eines Auftrags (0600).
    public func spoolFile(cloudDeviceID: String, jobID: Int32) -> URL {
        let safe = cloudDeviceID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return paths.spoolDirectory.appendingPathComponent("\(safe)-\(jobID).pdf")
    }

    public func writeSpool(_ data: Data, to url: URL) throws {
        try write(data, to: url, permissions: 0o600, adminGroup: false)
    }

    private func write(_ data: Data, to url: URL, permissions: Int, adminGroup: Bool = true) throws {
        try AtomicFile.write(data, to: url, permissions: permissions)
        if adminGroup { BridgeStore.applyAdminGroup(url.path) }
    }
}
