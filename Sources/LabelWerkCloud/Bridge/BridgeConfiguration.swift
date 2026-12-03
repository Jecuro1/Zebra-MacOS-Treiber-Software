import Foundation

/// Einstellungen der Brücke (Microsoft-365-Mandant und App-Registrierung).
public struct BridgeConfiguration: Codable, Equatable, Sendable {
    /// Mandant: Tenant-ID (GUID) oder Domäne (`contoso.onmicrosoft.com`).
    public var tenant: String
    /// Anwendungs-ID der App-Registrierung „LabelWerk UP-Brücke“.
    public var clientID: String
    public var redirectURI: String
    /// Abrufabstand in Sekunden (5…300, Standard 15).
    public var pollInterval: Double
    /// Angebotene Dokumentformate (Standard nur PDF).
    public var documentFormats: [String]
    public var enabled: Bool
    /// Warteschlangen, die nach der Registrierung automatisch veröffentlicht werden (Intune).
    public var publishQueues: [String]

    public static let defaultRedirectURI = "http://localhost"
    public static let defaultPollInterval: Double = 15
    public static let pollRange: ClosedRange<Double> = 5...300

    public init(tenant: String, clientID: String, redirectURI: String = BridgeConfiguration.defaultRedirectURI,
                pollInterval: Double = BridgeConfiguration.defaultPollInterval,
                documentFormats: [String] = ["application/pdf"], enabled: Bool = true, publishQueues: [String] = []) {
        self.tenant = tenant
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.pollInterval = pollInterval
        self.documentFormats = documentFormats
        self.enabled = enabled
        self.publishQueues = publishQueues
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tenant = (try? container.decode(String.self, forKey: .tenant)) ?? ""
        clientID = (try? container.decode(String.self, forKey: .clientID)) ?? ""
        redirectURI = (try? container.decode(String.self, forKey: .redirectURI)) ?? BridgeConfiguration.defaultRedirectURI
        pollInterval = (try? container.decode(Double.self, forKey: .pollInterval)) ?? BridgeConfiguration.defaultPollInterval
        documentFormats = (try? container.decode([String].self, forKey: .documentFormats)) ?? ["application/pdf"]
        enabled = (try? container.decode(Bool.self, forKey: .enabled)) ?? true
        publishQueues = (try? container.decode([String].self, forKey: .publishQueues)) ?? []
    }

    /// Fehler der Einstellungen (deutsch); leer, wenn alles stimmt.
    public func problems() -> [String] {
        var result: [String] = []
        if tenant.isEmpty {
            result.append("Der Mandant (Tenant-ID oder Domäne) fehlt.")
        } else if !DeviceCodeFlow.isValidTenant(tenant) {
            result.append("Der Mandant „\(tenant)“ ist ungültig.")
        }
        if clientID.isEmpty {
            result.append("Die Anwendungs-ID (Client-ID) fehlt.")
        } else if UUID(uuidString: clientID) == nil {
            result.append("Die Anwendungs-ID „\(clientID)“ ist keine GUID.")
        }
        if URL(string: redirectURI)?.scheme == nil {
            result.append("Die Weiterleitungs-URI „\(redirectURI)“ ist ungültig.")
        }
        if !BridgeConfiguration.pollRange.contains(pollInterval) {
            result.append("Der Abrufabstand muss zwischen 5 und 300 Sekunden liegen.")
        }
        return result
    }

    public var isValid: Bool { problems().isEmpty }

    /// Abrufabstand innerhalb der Grenzen.
    public var clampedPollInterval: Double {
        min(max(pollInterval, BridgeConfiguration.pollRange.lowerBound), BridgeConfiguration.pollRange.upperBound)
    }
}

/// Wirksame Einstellungen und ihre Herkunft.
public struct EffectiveBridgeConfiguration: Equatable, Sendable {
    public var configuration: BridgeConfiguration?
    /// Aus der Intune-Konfiguration (`UniversalPrint`): Änderungen über `configure` sind gesperrt.
    public var isManaged: Bool
    /// Hinweise zur verwalteten Konfiguration.
    public var issues: [String]

    /// Vorrang: verwaltetes `UniversalPrint` (Geräte-Plist), dann `bridge.json`.
    public static func resolve(managed: ManagedBridgeSettings.Result?, stored: BridgeConfiguration?)
        -> EffectiveBridgeConfiguration {
        if let managed, let configuration = managed.configuration {
            return EffectiveBridgeConfiguration(configuration: configuration, isManaged: true, issues: managed.issues)
        }
        return EffectiveBridgeConfiguration(configuration: stored, isManaged: false, issues: managed?.issues ?? [])
    }
}

/// Liest das `UniversalPrint`-Dictionary der verwalteten Geräte-Plist
/// (`/Library/Managed Preferences/com.labelwerk.app.plist`, Entwurf §A2).
///
/// Bewusst eigenständig (nur dieses eine Dictionary), damit der Dienst unabhängig vom übrigen
/// Schema der verwalteten Konfiguration bleibt. Werte wie in `ManagedConfigurationParser`:
/// Zahlen und Wahrheitswerte auch als Text.
public enum ManagedBridgeSettings {

    public static let devicePlistPath = "/Library/Managed Preferences/com.labelwerk.app.plist"
    public static let key = "UniversalPrint"

    public struct Result: Equatable, Sendable {
        /// `nil`, wenn kein (gültiges) `UniversalPrint` vorhanden ist.
        public var configuration: BridgeConfiguration?
        public var issues: [String]
    }

    /// Liest die Datei; `nil`, wenn sie fehlt. Mit `requireRootOwned` muss sie root gehören und
    /// darf für Gruppe und andere nicht beschreibbar sein (sonst ein Hinweis, keine Einstellungen).
    public static func read(plistAt path: String = devicePlistPath, requireRootOwned: Bool = true) -> Result? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: path) else { return nil }
        if requireRootOwned {
            let attributes = (try? fileManager.attributesOfItem(atPath: path)) ?? [:]
            let owner = (attributes[.ownerAccountID] as? NSNumber)?.intValue ?? -1
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777
            if owner != 0 || permissions & 0o022 != 0 {
                return Result(configuration: nil,
                              issues: ["\(path) gehört nicht root oder ist für andere beschreibbar – ignoriert."])
            }
        }
        guard let data = fileManager.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return Result(configuration: nil, issues: ["\(path) ist keine gültige Property-Liste."])
        }
        return parse(plist)
    }

    /// Wertet das oberste Dictionary der verwalteten Konfiguration aus.
    public static func parse(_ root: [String: Any]) -> Result? {
        guard let value = root[key] else { return nil }
        guard let dictionary = value as? [String: Any] else {
            return Result(configuration: nil, issues: ["UniversalPrint muss ein Dictionary sein."])
        }
        var issues: [String] = []
        let tenant = string(dictionary["TenantID"]) ?? ""
        let clientID = string(dictionary["ClientID"]) ?? ""
        let redirect = string(dictionary["RedirectURI"]) ?? BridgeConfiguration.defaultRedirectURI
        var poll = BridgeConfiguration.defaultPollInterval
        if let raw = dictionary["PollIntervalSeconds"] {
            if let number = double(raw) {
                if BridgeConfiguration.pollRange.contains(number) {
                    poll = number
                } else {
                    poll = min(max(number, 5), 300)
                    issues.append("UniversalPrint.PollIntervalSeconds \(number) liegt außerhalb 5…300 – auf \(Int(poll)) gesetzt.")
                }
            } else {
                issues.append("UniversalPrint.PollIntervalSeconds ist keine Zahl.")
            }
        }
        var enabled = true
        if let raw = dictionary["Enabled"] {
            if let flag = bool(raw) { enabled = flag } else { issues.append("UniversalPrint.Enabled ist kein Wahrheitswert.") }
        }
        let queues = (dictionary["PublishQueues"] as? [Any] ?? []).compactMap(string)
        let configuration = BridgeConfiguration(tenant: tenant, clientID: clientID, redirectURI: redirect,
                                                pollInterval: poll, enabled: enabled, publishQueues: queues)
        issues.append(contentsOf: configuration.problems().map { "UniversalPrint: \($0)" })
        return Result(configuration: configuration, issues: issues)
    }

    static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func double(_ value: Any) -> Double? {
        if let text = value as? String { return Double(text.trimmingCharacters(in: .whitespaces)) }
        if let number = value as? NSNumber { return number.doubleValue }
        if let number = value as? Int { return Double(number) }
        if let number = value as? Double { return number }
        return nil
    }

    static func bool(_ value: Any) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let text = value as? String {
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "yes", "1", "ja": return true
            case "false", "no", "0", "nein": return false
            default: return nil
            }
        }
        if let number = value as? NSNumber { return number.intValue != 0 }
        return nil
    }
}
