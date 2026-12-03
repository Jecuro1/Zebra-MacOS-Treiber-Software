import Foundation
import LabelWerkKit

/// Kennung eines lokalen CUPS-Auftrags (`LabelWerk_lager-7`).
public struct LocalJobID: Sendable, Equatable, Hashable, CustomStringConvertible {
    public var queue: String
    public var number: Int

    public init(queue: String, number: Int) {
        self.queue = queue
        self.number = number
    }

    /// Aus `Q-123` (die Nummer folgt dem letzten Bindestrich).
    public init?(_ text: String) {
        guard let dash = text.lastIndex(of: "-"), let number = Int(text[text.index(after: dash)...]), number > 0 else {
            return nil
        }
        let queue = String(text[..<dash])
        guard !queue.isEmpty else { return nil }
        self.init(queue: queue, number: number)
    }

    public var description: String { "\(queue)-\(number)" }

    /// Wertet die Ausgabe von `lp` aus: „request id is Q-123 (1 file(s))“.
    public static func parse(lpOutput: String) -> LocalJobID? {
        for line in lpOutput.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: "request id is ", options: .caseInsensitive) else { continue }
            let rest = line[range.upperBound...]
            let token = rest.split(separator: " ").first.map(String.init) ?? ""
            if let id = LocalJobID(token) { return id }
        }
        return nil
    }
}

/// Ziel der abgerufenen Dokumente: die LabelWerk-Warteschlangen in CUPS.
public protocol PrintSink: Sendable {
    func submit(pdf: URL, queue: String, copies: Int, title: String, user: String) async throws -> LocalJobID
    func state(of job: LocalJobID) async throws -> LocalJobState
    func cancel(_ job: LocalJobID) async
}

/// `lp -d <queue> -n <copies> -t <title> -U <user> -o lwSource=UniversalPrint <pdf>`.
///
/// Zustand über IPP Get-Job-Attributes an `http://localhost:631/jobs` (eigener Codec,
/// `requesting-user-name root`), sonst über `lpstat -W not-completed -o <queue>`.
public struct LPPrintSink: PrintSink {
    public var cupsURL: URL
    private let transport: URLSessionTransport

    public init(cupsURL: URL = URL(string: "http://localhost:631/jobs")!) {
        self.cupsURL = cupsURL
        self.transport = URLSessionTransport(allowInsecureLoopback: true, maximumResponseBytes: 1_000_000)
    }

    /// Titel und Benutzer für `lp` (keine Steuerzeichen, begrenzte Länge).
    static func clean(_ text: String, limit: Int) -> String {
        let filtered = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespaces)
            .prefix(limit).description
    }

    /// Argumente für `lp`.
    public static func lpArguments(pdf: URL, queue: String, copies: Int, title: String, user: String) -> [String] {
        var arguments = ["-d", queue, "-n", String(min(max(copies, 1), 999))]
        let cleanTitle = clean(title, limit: 200)
        arguments += ["-t", cleanTitle.isEmpty ? "Universal Print" : cleanTitle]
        // Benutzernamen aus Universal Print sind UPNs (anna@contoso.com); CUPS erlaubt keine Leerzeichen.
        let cleanUser = clean(user, limit: 255).replacingOccurrences(of: " ", with: "_")
        if !cleanUser.isEmpty { arguments += ["-U", cleanUser] }
        arguments += ["-o", "lwSource=UniversalPrint", pdf.path]
        return arguments
    }

    public func submit(pdf: URL, queue: String, copies: Int, title: String, user: String) async throws -> LocalJobID {
        let lp = CommandRunner.locate("lp")
        let result = try await CommandRunner.run(lp, LPPrintSink.lpArguments(pdf: pdf, queue: queue, copies: copies,
                                                                            title: title, user: user), timeout: 60)
        guard result.status == 0, let id = LocalJobID.parse(lpOutput: result.stdout + "\n" + result.stderr) else {
            let detail = result.stderr.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Status \(result.status)"
            throw CloudError.printing("lp für „\(queue)“ fehlgeschlagen: \(detail)")
        }
        return id
    }

    public func state(of job: LocalJobID) async throws -> LocalJobState {
        if let state = try? await ippState(of: job) { return state }
        return try await lpstatState(of: job)
    }

    func ippState(of job: LocalJobID) async throws -> LocalJobState {
        let message = INFRARequests.localGetJobAttributes(jobURI: "ipp://localhost/jobs/\(job.number)", requestID: 1)
        let request = HTTPRequest(method: "POST", url: cupsURL, headers: ["Content-Type": "application/ipp"],
                                  body: IPPCodec.encode(message), timeout: 10)
        let response = try await transport.send(request)
        guard response.status == 200 else { throw CloudError.http(status: response.status, message: "CUPS") }
        let decoded = try IPPCodec.decode(response.body)
        guard decoded.isSuccess else { throw CloudError.ipp(status: decoded.code, message: decoded.statusMessage ?? "") }
        let parsed = INFRAResponses.jobState(in: decoded)
        guard let state = parsed.state else { throw CloudError.invalidResponse("job-state fehlt") }
        return LocalJobState(cupsState: state.rawValue, printerReasons: parsed.reasons)
    }

    func lpstatState(of job: LocalJobID) async throws -> LocalJobState {
        let lpstat = CommandRunner.locate("lpstat")
        let open = try await CommandRunner.run(lpstat, ["-W", "not-completed", "-o", job.queue], timeout: 15)
        let token = job.description
        let isOpen = open.stdout.split(whereSeparator: \.isNewline)
            .contains { $0.split(separator: " ").first.map(String.init) == token }
        guard isOpen else { return LocalJobState(cupsState: 9) }
        let reasons = await queueReasons(job.queue)
        return LocalJobState(cupsState: 5, printerReasons: reasons)
    }

    func queueReasons(_ queue: String) async -> [String] {
        let lpoptions = CommandRunner.locate("lpoptions")
        guard let result = try? await CommandRunner.run(lpoptions, ["-p", queue], timeout: 10), result.status == 0 else {
            return []
        }
        return (CUPSQueueLister.parseLpoptions(result.stdout)["printer-state-reasons"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0 != "none" && !$0.isEmpty }
    }

    public func cancel(_ job: LocalJobID) async {
        let cancel = CommandRunner.locate("cancel")
        _ = try? await CommandRunner.run(cancel, [job.description], timeout: 15)
    }
}
