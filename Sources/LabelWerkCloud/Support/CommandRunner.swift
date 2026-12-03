import Foundation

/// Startet Hilfsprogramme (`lp`, `lpstat`, `lpoptions`, `cancel`, `launchctl`): gesucht zuerst
/// in `$PATH` (Tests legen Nachbildungen dorthin), dann an den Systempfaden.
public enum CommandRunner {

    public struct Result: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
    }

    public static func locate(_ name: String, fallbacks: [String] = []) -> String {
        let fileManager = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = "\(directory)/\(name)"
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        let defaults = fallbacks.isEmpty ? ["/usr/bin/\(name)", "/usr/sbin/\(name)", "/bin/\(name)"] : fallbacks
        return defaults.first { fileManager.isExecutableFile(atPath: $0) } ?? defaults.first ?? name
    }

    /// Prozess, der nach Zeitablauf beendet wird.
    private final class Handle: @unchecked Sendable {
        let process: Process
        init(_ process: Process) { self.process = process }
    }

    /// Führt ein Programm auf einem eigenen Thread aus. Ausgaben in englischer Sprache (`LC_ALL=C`).
    public static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 30,
                           environment extra: [String: String] = [:]) async throws -> Result {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw CloudError.printing("„\(executable)“ wurde nicht gefunden.")
        }
        var environment = ProcessInfo.processInfo.environment
        for key in ["LC_ALL", "LANG", "LC_MESSAGES"] { environment[key] = "C" }
        for (key, value) in extra { environment[key] = value }
        let finalEnvironment = environment
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, any Error>) in
            Thread.detachNewThread {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = finalEnvironment
                let output = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                process.standardInput = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: CloudError.printing(
                        "„\(executable)“ konnte nicht gestartet werden: \(error.localizedDescription)"))
                    return
                }
                let handle = Handle(process)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if handle.process.isRunning { handle.process.terminate() }
                }
                let errorBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                Thread.detachNewThread {
                    errorBox.set(errors.fileHandleForReading.readDataToEndOfFile())
                    group.leave()
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: Result(status: process.terminationStatus,
                                                      stdout: String(decoding: data, as: UTF8.self),
                                                      stderr: String(decoding: errorBox.get(), as: UTF8.self)))
            }
        }
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }
}
