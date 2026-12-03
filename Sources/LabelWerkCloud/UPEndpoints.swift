import Foundation
import LabelWerkKit

/// Adressen der Microsoft-Dienste, mit denen die Brücke spricht.
///
/// Druck- und Tokenadressen je Drucker liefert die Registrierung (`print_svc_url`,
/// `device_token_url`). Für Tests lassen sich alle Basisadressen über
/// ``fromEnvironment(_:)`` auf den nachgebildeten Dienst umlenken – aber nur auf Loopback-Adressen.
public struct UPEndpoints: Codable, Equatable, Sendable {
    /// Microsoft Entra ID (OAuth 2.0, Gerätecode-Ablauf).
    public var loginBase: URL
    /// Registrierungsdienst für Universal-Print-Drucker.
    public var register: URL
    /// Microsoft Graph (Freigaben, Löschen von Druckern).
    public var graph: URL
    /// Bereich (`scope`) des Administrator-Tokens für die Registrierung.
    public var printScope: String
    /// Bereich für Microsoft Graph (Freigabe anlegen).
    public var graphScope: String
    /// Klartext-HTTP auf Loopback-Adressen erlauben (nur nachgebildeter Dienst).
    public var allowInsecureLoopback: Bool

    public init(loginBase: URL, register: URL, graph: URL, printScope: String,
                graphScope: String = "https://graph.microsoft.com/PrinterShare.ReadWrite.All",
                allowInsecureLoopback: Bool = false) {
        self.loginBase = loginBase
        self.register = register
        self.graph = graph
        self.printScope = printScope
        self.graphScope = graphScope
        self.allowInsecureLoopback = allowInsecureLoopback
    }

    /// Die Adressen von Microsoft.
    public static let production = UPEndpoints(
        loginBase: URL(string: "https://login.microsoftonline.com")!,
        register: URL(string: "https://register.print.microsoft.com/api/v1.0/register")!,
        graph: URL(string: "https://graph.microsoft.com/v1.0")!,
        printScope: "https://print.print.microsoft.com/.default",
        graphScope: "https://graph.microsoft.com/PrinterShare.ReadWrite.All",
        allowInsecureLoopback: false
    )

    /// Umgebungsvariable mit den umgelenkten Adressen (JSON, Schlüssel wie die Eigenschaften).
    public static let overrideVariable = "LW_UP_ENDPOINTS_OVERRIDE"
    /// Muss `1` sein, damit ``overrideVariable`` gilt.
    public static let allowInsecureVariable = "LW_UP_ALLOW_INSECURE_LOOPBACK"

    /// Adressen aus der Umgebung: nur wenn ``overrideVariable`` gültiges JSON enthält,
    /// ``allowInsecureVariable`` `1` ist **und** jede Adresse auf einen Loopback-Host zeigt;
    /// sonst ``production``.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment)
        -> UPEndpoints {
        override(from: environment) ?? .production
    }

    /// Umgelenkte Adressen oder `nil` (dann gilt ``production``).
    public static func override(from environment: [String: String]) -> UPEndpoints? {
        guard environment[allowInsecureVariable] == "1",
              let json = environment[overrideVariable], !json.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return nil }
        func url(_ key: String) -> URL? {
            guard let text = object[key] as? String, let url = URL(string: text), let host = url.host,
                  QueueAdoption.isLoopbackHost(host),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        guard let login = url("loginBase"), let register = url("register"), let graph = url("graph") else {
            return nil
        }
        let scope = (object["printScope"] as? String) ?? production.printScope
        let graphScope = (object["graphScope"] as? String) ?? production.graphScope
        return UPEndpoints(loginBase: login, register: register, graph: graph, printScope: scope,
                           graphScope: graphScope, allowInsecureLoopback: true)
    }

    /// JSON für ``overrideVariable`` (vom nachgebildeten Dienst ausgegeben).
    public func overrideJSON() -> String {
        let object: [String: Any] = [
            "loginBase": loginBase.absoluteString,
            "register": register.absoluteString,
            "graph": graph.absoluteString,
            "printScope": printScope,
            "graphScope": graphScope,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// `true`, wenn die Adressen nicht die von Microsoft sind.
    public var isOverridden: Bool { self != .production }

    /// Hosts, die `labelwerk-up doctor` prüft.
    public var doctorHosts: [String] {
        var hosts = [loginBase.host, register.host, graph.host].compactMap { $0 }
        if !isOverridden { hosts.append("print.print.microsoft.com") }
        var seen = Set<String>()
        return hosts.filter { seen.insert($0).inserted }
    }

    /// Transport für diese Adressen.
    public func makeTransport() -> URLSessionTransport {
        URLSessionTransport(allowInsecureLoopback: allowInsecureLoopback)
    }
}
