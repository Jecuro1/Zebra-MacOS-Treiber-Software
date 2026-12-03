import Foundation

/// Uhr und Warten – in Tests durch ``ManualClock`` ersetzt, damit Wartezeiten (Gerätecode,
/// Registrierung, Rückzug) sofort vergehen.
public protocol CloudClock: Sendable {
    func now() -> Date
    func sleep(seconds: Double) async throws
}

/// Echte Uhr.
public struct SystemClock: CloudClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(seconds: Double) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Uhr für Tests: `sleep` stellt nur die Zeit vor.
public final class ManualClock: CloudClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var sleeps: [Double] = []

    public init(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = start
    }

    public func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func sleep(seconds: Double) async throws {
        try Task.checkCancellation()
        record(seconds)
        await Task.yield()
    }

    private func record(_ seconds: Double) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        sleeps.append(seconds)
        lock.unlock()
    }

    public func advance(_ seconds: Double) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    /// Bisherige Wartezeiten.
    public var recordedSleeps: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return sleeps
    }
}

/// Protokoll der Brücke: Zeilen mit ISO-Zeitstempel auf stderr (launchd leitet sie in
/// `/Library/Logs/LabelWerk/upbridge.log`). Token, Codes nach der Freigabe und Dokumentinhalte
/// werden nie protokolliert.
public protocol BridgeLogger: Sendable {
    func log(_ level: BridgeLogLevel, _ message: String)
}

public enum BridgeLogLevel: String, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARNUNG"
    case error = "FEHLER"
}

extension BridgeLogger {
    public func info(_ message: String) { log(.info, message) }
    public func warning(_ message: String) { log(.warning, message) }
    public func error(_ message: String) { log(.error, message) }
    public func debug(_ message: String) { log(.debug, message) }
}

/// Schreibt auf stderr.
public struct StderrLogger: BridgeLogger {
    public var verbose: Bool

    public init(verbose: Bool = false) {
        self.verbose = verbose
    }

    public func log(_ level: BridgeLogLevel, _ message: String) {
        if level == .debug && !verbose { return }
        let formatter = ISO8601DateFormatter()
        let line = "\(formatter.string(from: Date())) [\(level.rawValue)] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}

/// Sammelt Zeilen (Tests).
public final class MemoryLogger: BridgeLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    public init() {}

    public func log(_ level: BridgeLogLevel, _ message: String) {
        lock.lock()
        storage.append("[\(level.rawValue)] \(message)")
        lock.unlock()
    }

    public var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
