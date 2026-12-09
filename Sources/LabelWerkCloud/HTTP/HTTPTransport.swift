import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LabelWerkKit

/// Eine HTTP-Anfrage der Universal-Print-Brücke (ohne URLSession-Typen, damit Dienst und Tests
/// dieselbe Form verwenden).
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    /// Kopfzeilen; Namen ohne Rücksicht auf Groß-/Kleinschreibung (``header(_:)``).
    public var headers: [String: String]
    public var body: Data
    /// Zeitlimit in Sekunden (Standard 60 s, Fetch-Document 300 s).
    public var timeout: TimeInterval

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data = Data(),
                timeout: TimeInterval = 60) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    /// Wert einer Kopfzeile (Name ohne Rücksicht auf Groß-/Kleinschreibung).
    public func header(_ name: String) -> String? {
        HTTPHeaders.value(name, in: headers)
    }

    /// Bearer-Token aus `Authorization`, falls vorhanden.
    public var bearerToken: String? {
        guard let value = header("Authorization"), value.lowercased().hasPrefix("bearer ") else { return nil }
        return String(value.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
    }

    /// Formularfelder eines `application/x-www-form-urlencoded`-Inhalts.
    public var formFields: [String: String] { FormEncoding.decode(body) }

    /// Abfrageparameter der URL.
    public var queryItems: [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            result[item.name] = item.value ?? ""
        }
        return result
    }
}

/// Antwort auf eine ``HTTPRequest``.
public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        HTTPHeaders.value(name, in: headers)
    }

    public var isSuccess: Bool { (200..<300).contains(status) }

    /// JSON-Antwort mit `Content-Type: application/json`.
    public static func json(_ status: Int, _ object: Any) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    /// Antwortinhalt als JSON-Objekt (sonst `nil`).
    public var jsonObject: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

/// Überträgt HTTP-Anfragen. Produktiv ``URLSessionTransport``, in Tests der nachgebildete Dienst.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

enum HTTPHeaders {
    static func value(_ name: String, in headers: [String: String]) -> String? {
        if let exact = headers[name] { return exact }
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

/// `application/x-www-form-urlencoded`.
public enum FormEncoding {
    /// Zeichen, die in Formularwerten unkodiert bleiben dürfen.
    private static let allowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    public static func encode(_ fields: [(String, String)]) -> Data {
        let text = fields.map { name, value in
            "\(escape(name))=\(escape(value))"
        }.joined(separator: "&")
        return Data(text.utf8)
    }

    public static func escape(_ text: String) -> String {
        // Nur ASCII-Buchstaben und Ziffern unkodiert (CharacterSet.alphanumerics umfasst auch Umlaute).
        var result = ""
        for byte in Array(text.utf8) {
            let scalar = Unicode.Scalar(byte)
            if byte < 0x80, allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    public static func decode(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        let text = String(decoding: data, as: UTF8.self)
        for pair in text.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = unescape(String(parts[0]))
            let value = parts.count > 1 ? unescape(String(parts[1])) : ""
            result[name] = value
        }
        return result
    }

    private static func unescape(_ text: String) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
}

/// Regeln für Ziele der Brücke: HTTPS, Klartext-HTTP nur auf Loopback-Adressen und nur, wenn
/// ausdrücklich erlaubt (nachgebildeter Dienst, lokales CUPS).
public enum TransportPolicy {

    /// `true`, wenn `url` angesprochen werden darf.
    public static func isAllowed(_ url: URL, allowInsecureLoopback: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        if scheme == "https" { return true }
        if scheme == "http" { return allowInsecureLoopback && QueueAdoption.isLoopbackHost(host) }
        return false
    }

    /// Anfrage für eine Weiterleitung von `original` nach `target` bzw. `nil`, wenn sie nicht erlaubt ist:
    /// nur erlaubte Ziele (``isAllowed(_:allowInsecureLoopback:)``), und der `Authorization`-Kopf
    /// entfällt, sobald sich der Host ändert (wie ``UpdateRedirectPolicy`` der Updates).
    public static func redirect(from original: HTTPRequest, to target: URL, status: Int,
                                allowInsecureLoopback: Bool) -> HTTPRequest? {
        guard isAllowed(target, allowInsecureLoopback: allowInsecureLoopback) else { return nil }
        var request = original
        request.url = target
        if status == 303 || ((status == 301 || status == 302) && original.method == "POST") {
            request.method = "GET"
            request.body = Data()
            request.headers = request.headers.filter { $0.key.lowercased() != "content-type" }
        }
        let sameHost = original.url.host?.lowercased() == target.host?.lowercased()
            && original.url.port == target.port
            && original.url.scheme?.lowercased() == target.scheme?.lowercased()
        if !sameHost {
            request.headers = request.headers.filter { $0.key.lowercased() != "authorization" }
        }
        return request
    }
}

/// HTTP über URLSession: flüchtige Konfiguration ohne Cookies und Zwischenspeicher, eigene
/// Behandlung von Weiterleitungen (``TransportPolicy``), Antwortgröße begrenzt.
public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {

    public let allowInsecureLoopback: Bool
    /// Größte angenommene Antwort (Fetch-Document bis 100 MB).
    public let maximumResponseBytes: Int
    public static let maximumRedirects = 10

    public init(allowInsecureLoopback: Bool = false, maximumResponseBytes: Int = 110 * 1024 * 1024) {
        self.allowInsecureLoopback = allowInsecureLoopback
        self.maximumResponseBytes = maximumResponseBytes
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var current = request
        for _ in 0...URLSessionTransport.maximumRedirects {
            guard TransportPolicy.isAllowed(current.url, allowInsecureLoopback: allowInsecureLoopback) else {
                throw CloudError.insecureEndpoint(current.url.absoluteString)
            }
            let response = try await sendOnce(current)
            if [301, 302, 303, 307, 308].contains(response.status),
               let location = response.header("Location"),
               let target = URL(string: location, relativeTo: current.url)?.absoluteURL {
                guard let next = TransportPolicy.redirect(from: current, to: target, status: response.status,
                                                          allowInsecureLoopback: allowInsecureLoopback) else {
                    throw CloudError.insecureEndpoint(target.absoluteString)
                }
                current = next
                continue
            }
            return response
        }
        throw CloudError.network("Zu viele Weiterleitungen")
    }

    private func sendOnce(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        urlRequest.httpShouldHandleCookies = false
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if !request.body.isEmpty || request.method == "POST" || request.method == "PUT" {
            urlRequest.httpBody = request.body
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = request.timeout
        configuration.timeoutIntervalForResource = max(request.timeout, 60)

        let delegate = TransportDelegate(limit: maximumResponseBytes)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: urlRequest)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPResponse, any Error>) in
                delegate.start(task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

/// Delegate einer einzelnen Übertragung: sammelt die Antwort und folgt Weiterleitungen nie selbst.
private final class TransportDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPResponse, any Error>?
    private var task: URLSessionTask?
    private var body = Data()
    private var tooLarge = false
    private var cancelled = false

    init(limit: Int) {
        self.limit = limit
    }

    func start(_ task: URLSessionTask, continuation: CheckedContinuation<HTTPResponse, any Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.task = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Weiterleitungen wertet URLSessionTransport selbst aus (Regeln für Ziel und Token).
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        var overflow = false
        if body.count + data.count > limit {
            tooLarge = true
            overflow = true
        } else {
            body.append(data)
        }
        lock.unlock()
        if overflow { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        let outcome: Result<HTTPResponse, any Error>
        if tooLarge {
            outcome = .failure(CloudError.network("Die Antwort des Servers ist zu groß"))
        } else if cancelled {
            outcome = .failure(CancellationError())
        } else if let error {
            outcome = .failure(TransportDelegate.map(error))
        } else if let response = task.response as? HTTPURLResponse {
            var headers: [String: String] = [:]
            for (key, value) in response.allHeaderFields {
                headers[String(describing: key)] = String(describing: value)
            }
            outcome = .success(HTTPResponse(status: response.statusCode, headers: headers, body: body))
        } else {
            outcome = .failure(CloudError.network("Keine gültige Antwort des Servers"))
        }
        lock.unlock()
        continuation?.resume(with: outcome)
    }

    static func map(_ error: any Error) -> CloudError {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return .network("Keine Internetverbindung")
            case .timedOut:
                return .network("Zeitüberschreitung")
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
                return .network("Server nicht erreichbar")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return .network("Keine sichere Verbindung möglich")
            default:
                break
            }
        }
        return .network(error.localizedDescription)
    }
}
