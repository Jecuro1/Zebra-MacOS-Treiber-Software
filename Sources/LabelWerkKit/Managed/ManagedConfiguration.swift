import Foundation
import LabelWerkCore

// MARK: - Verwaltete Konfiguration (Intune)

/// Die von der IT verteilte Konfiguration (Intune › „Preference file“ bzw. Konfigurationsprofil,
/// Domäne ``domain``), gelesen von ``ManagedConfigurationParser`` – Schema siehe
/// docs/design/intune-universal-print-signing.md §A2.
///
/// Jede Vorgabe ist optional: `nil` heißt „nicht verwaltet“. Reiner Foundation-Code (auch unter
/// Linux): Lesen der Datei bzw. von `UserDefaults` und alle Änderungen an CUPS übernehmen App und
/// `lwctl managed`.
public struct ManagedConfiguration: Equatable, Sendable, Codable {
    /// Höchste Schemaversion, die diese Version versteht (`ConfigurationVersion`).
    public static let supportedSchemaVersion = 1
    /// Einstellungsdomäne = Bundle-ID der App (eingefroren, Entscheidung D1).
    public static let domain = "com.labelwerk.app"
    /// Vom Gerätekanal geschriebene Datei (root:wheel 0644).
    public static let devicePlistPath = "/Library/Managed Preferences/com.labelwerk.app.plist"

    /// Reservierte Schlüssel der obersten Ebene (PascalCase). Die App schreibt sie nie in
    /// `UserDefaults`.
    public static let reservedKeys: [String] = [
        "ConfigurationVersion", "ConfigurationRevision", "Printers", "DefaultPrintSettings", "DiscoveryNetworks",
        "AllowUserDiscoveryNetworks", "AllowUserPrinters", "LockPrinterSettings", "UpdatesEnabled",
        "HiddenFeatures", "SkipOnboarding", "LaunchAtLogin", "AppPreferences", "UniversalPrint",
    ]

    /// `ConfigurationVersion` (Standard 1).
    public var schemaVersion: Int
    /// `ConfigurationRevision`: freier Text der IT (nur Anzeige).
    public var revision: String
    /// Verwaltete Drucker (`Printers`). `nil` und `[]` bedeuten beide „keine verwalteten Drucker“
    /// (der Schlüssel fehlt bzw. die Liste ist leer) – ausgenommen ``keepsPreviousPrinters``.
    public var printers: [ManagedPrinter]?
    /// `true`, wenn `Printers` nicht ausgewertet werden konnte (neuere Schemaversion oder kein
    /// Listentyp). Dann sind ``printers`` `nil`, und App wie `lwctl managed apply` behalten die zuletzt
    /// angewendeten verwalteten Drucker unverändert (kein Abgleich).
    public var keepsPreviousPrinters: Bool
    /// `DefaultPrintSettings`: Grundeinstellungen aller verwalteten Drucker und Startwerte für
    /// Drucker, die Benutzer hinzufügen (``ManagedSettingsPatch/applied(to:)``).
    public var defaultSettingsKeys: ManagedSettingsPatch?
    /// `DiscoveryNetworks` (geprüft mit `DiscoveryNetworks.parse`; ungültige Einträge entfallen).
    public var discoveryNetworks: [String]?
    public var allowUserDiscoveryNetworks: Bool?
    public var allowUserPrinters: Bool?
    /// `LockPrinterSettings` (Standard für `Printers[].Locked`; ohne Angabe gesperrt).
    public var lockPrinterSettings: Bool?
    public var updatesEnabled: Bool?
    public var hiddenFeatures: Set<ManagedFeature>
    /// `SkipOnboarding`; ohne Angabe `true`, wenn verwaltete Drucker vorhanden sind
    /// (``effectiveSkipOnboarding``).
    public var skipOnboarding: Bool?
    public var launchAtLogin: Bool?
    public var appPreferences: ManagedAppPreferences
    /// `UniversalPrint` (Einstellungen der UP-Brücke, gelesen von `labelwerk-up`).
    public var universalPrint: ManagedUniversalPrint?
    /// Vorhandene bekannte Schlüssel der obersten Ebene (sortiert).
    public var managedKeys: [String]

    public init(schemaVersion: Int = 1, revision: String = "", printers: [ManagedPrinter]? = nil,
                keepsPreviousPrinters: Bool = false, defaultSettingsKeys: ManagedSettingsPatch? = nil,
                discoveryNetworks: [String]? = nil, allowUserDiscoveryNetworks: Bool? = nil,
                allowUserPrinters: Bool? = nil, lockPrinterSettings: Bool? = nil, updatesEnabled: Bool? = nil,
                hiddenFeatures: Set<ManagedFeature> = [], skipOnboarding: Bool? = nil, launchAtLogin: Bool? = nil,
                appPreferences: ManagedAppPreferences = ManagedAppPreferences(),
                universalPrint: ManagedUniversalPrint? = nil, managedKeys: [String] = []) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.printers = printers
        self.keepsPreviousPrinters = keepsPreviousPrinters
        self.defaultSettingsKeys = defaultSettingsKeys
        self.discoveryNetworks = discoveryNetworks
        self.allowUserDiscoveryNetworks = allowUserDiscoveryNetworks
        self.allowUserPrinters = allowUserPrinters
        self.lockPrinterSettings = lockPrinterSettings
        self.updatesEnabled = updatesEnabled
        self.hiddenFeatures = hiddenFeatures
        self.skipOnboarding = skipOnboarding
        self.launchAtLogin = launchAtLogin
        self.appPreferences = appPreferences
        self.universalPrint = universalPrint
        self.managedKeys = managedKeys
    }

    /// Nichts verwaltet (kein bekannter Schlüssel vorhanden).
    public var isEmpty: Bool { managedKeys.isEmpty }

    /// `SkipOnboarding`, ohne Angabe `true` bei mindestens einem verwalteten Drucker.
    public var effectiveSkipOnboarding: Bool { skipOnboarding ?? !(printers ?? []).isEmpty }

    /// Ist die Funktion per `HiddenFeatures` ausgeblendet?
    public func isHidden(_ feature: ManagedFeature) -> Bool { hiddenFeatures.contains(feature) }
}

// MARK: - Drucker

/// Ein verwalteter Drucker (`Printers[]`), vollständig aufgelöst.
public struct ManagedPrinter: Equatable, Sendable, Codable, Identifiable {
    /// `ID`: stabile Kennung der IT (`[A-Za-z0-9._-]{1,64}`); UUID und Warteschlangennamen hängen
    /// nur von ihr ab (``ManagedIdentity``).
    public var id: String
    /// `Name`: Anzeigename und CUPS-Beschreibung.
    public var name: String
    public var host: String
    public var port: Int
    /// Katalogkennung (`nil` = `generic`).
    public var modelID: String?
    public var resolution: Resolution
    public var language: PrinterLanguage
    public var location: String?
    /// Name der CUPS-Warteschlange (`QueueName` bzw. `LabelWerk_<ID>`).
    public var queueName: String
    /// Etikettenformat (`Stock`, `LabelSize` oder das Standardformat des Modells).
    public var stock: ManagedStockRef
    /// `true`, wenn `Stock` oder `LabelSize` ausdrücklich angegeben ist.
    public var stockIsExplicit: Bool
    /// Aufgelöste Einstellungen (`DefaultPrintSettings` + `Settings`, ``ManagedPrintSettings``), ohne
    /// Etikettengröße (die folgt aus ``stock``).
    public var settings: PrintSettings
    /// ``ManagedPrintSettings/fingerprint(_:)`` von ``settings``.
    public var settingsFingerprint: String
    public var labelTypes: [ManagedLabelType]
    /// `Default`: Standarddrucker des Systems.
    public var isDefault: Bool
    /// `Locked` (Standard `LockPrinterSettings`, sonst `true`).
    public var isLocked: Bool
    /// `UniversalPrint`: Hinweis für die UP-Brücke.
    public var publishToUniversalPrint: Bool

    public init(id: String, name: String, host: String, port: Int = 9100, modelID: String?,
                resolution: Resolution = .dpi203, language: PrinterLanguage = .zpl, location: String? = nil,
                queueName: String? = nil, stock: ManagedStockRef, stockIsExplicit: Bool = true,
                settings: PrintSettings = .default, labelTypes: [ManagedLabelType] = [], isDefault: Bool = false,
                isLocked: Bool = true, publishToUniversalPrint: Bool = false) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.modelID = modelID
        self.resolution = resolution
        self.language = language
        self.location = location
        self.queueName = queueName ?? ManagedIdentity.defaultQueueName(managedID: id)
        self.stock = stock
        self.stockIsExplicit = stockIsExplicit
        self.settings = settings
        self.settingsFingerprint = ManagedPrintSettings.fingerprint(settings)
        self.labelTypes = labelTypes
        self.isDefault = isDefault
        self.isLocked = isLocked
        self.publishToUniversalPrint = publishToUniversalPrint
    }

    /// Katalogmodell (`nil` bei `generic`).
    public var model: PrinterModel? { modelID.flatMap { ModelCatalog.shared.model(id: $0) } }

    /// UUID des Druckers in der App (``ManagedIdentity/printerUUID(managedID:)``).
    public var uuid: UUID { ManagedIdentity.printerUUID(managedID: id) }
}

/// Ein verwalteter Etikettentyp (`Printers[].LabelTypes[]`).
public struct ManagedLabelType: Equatable, Sendable, Codable, Identifiable {
    /// `ID` (eindeutig je Drucker, ohne Groß-/Kleinschreibung).
    public var id: String
    public var name: String
    public var stock: ManagedStockRef
    public var overrides: LabelTypeOverrides
    /// Ausdrücklicher `QueueName` (`nil` = ``ManagedIdentity/labelTypeQueueName(printerQueue:type:)``).
    public var queueName: String?

    public init(id: String, name: String, stock: ManagedStockRef, overrides: LabelTypeOverrides = LabelTypeOverrides(),
                queueName: String? = nil) {
        self.id = id
        self.name = name
        self.stock = stock
        self.overrides = overrides
        self.queueName = queueName
    }
}

/// Etikettenformat eines verwalteten Druckers bzw. Etikettentyps.
public enum ManagedStockRef: Hashable, Sendable, Codable {
    /// Katalogformat (`Stock`, z. B. `w4h6in`).
    case catalog(String)
    /// Freie Größe (`LabelSize`, z. B. `104x76.2mm`) als verwaltetes eigenes Format.
    case custom(widthMM: Double, heightMM: Double)

    /// Präfix der Kennung verwalteter eigener Formate: `managed-104x76.2mm`.
    public static let customIDPrefix = "managed-"

    /// Kennung des Formats (`LabelStock.id`).
    public var stockID: String {
        switch self {
        case .catalog(let id): return id
        case .custom(let width, let height):
            return Self.customIDPrefix + LabelSizing.format(width, decimalSeparator: ".") + "x"
                + LabelSizing.format(height, decimalSeparator: ".") + "mm"
        }
    }

    /// Das Format: Katalogformat (`nil`, wenn unbekannt) bzw. ein eigenes Format mit 3 mm Lücke.
    public func labelStock(catalog: ModelCatalog = .shared) -> LabelStock? {
        switch self {
        case .catalog(let id):
            return catalog.stock(id: id)
        case .custom(let width, let height):
            return LabelStock(id: stockID, name: "Etikett " + LabelSizing.sizeText(widthMM: width, heightMM: height),
                              widthMM: width, heightMM: height, gapMM: 3, tracking: .gap, category: .custom,
                              isCustom: true)
        }
    }

    /// Größe als Seitengröße der Warteschlange (`nil`, wenn das Katalogformat unbekannt ist).
    public func queueLabelSize(catalog: ModelCatalog = .shared) -> QueueLabelSize? {
        labelStock(catalog: catalog).map(QueueLabelSize.init(stock:))
    }

    private enum CodingKeys: String, CodingKey { case stock, widthMM, heightMM }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try c.decodeIfPresent(String.self, forKey: .stock) {
            self = .catalog(id)
        } else {
            self = .custom(widthMM: try c.decode(Double.self, forKey: .widthMM),
                           heightMM: try c.decode(Double.self, forKey: .heightMM))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .catalog(let id):
            try c.encode(id, forKey: .stock)
        case .custom(let width, let height):
            try c.encode(width, forKey: .widthMM)
            try c.encode(height, forKey: .heightMM)
        }
    }
}

// MARK: - Funktionen, App-Einstellungen, Universal Print

/// Ausblendbare Funktionen (`HiddenFeatures`).
public enum ManagedFeature: String, CaseIterable, Sendable, Codable, Comparable {
    case designer, terminal, tools, files, network, maintenance, rfid, firmware
    /// Seitenleiste „Treiber & Warteschlangen“.
    case driver
    case developerMode, demoPrinter, universalPrint

    public static func < (lhs: ManagedFeature, rhs: ManagedFeature) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Wert ohne Beachtung der Groß-/Kleinschreibung (`Designer`, `developermode` …).
    public init?(managedValue: String) {
        let key = managedValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let match = ManagedFeature.allCases.first(where: { $0.rawValue.lowercased() == key }) else { return nil }
        self = match
    }
}

/// Erzwungene App-Einstellungen (`AppPreferences`, Namen wie die Felder von `AppPreferences` der
/// App). `nil` = nicht verwaltet.
public struct ManagedAppPreferences: Equatable, Sendable, Codable {
    /// Erlaubte Werte von ``appearance`` (`AppearancePreference` der App).
    public static let appearanceValues = ["system", "light", "dark"]
    /// Erlaubte Werte von ``measurementUnit`` (`MeasurementUnit` der App).
    public static let measurementUnitValues = ["millimeters", "inches", "dots"]
    /// Bereich von ``pollInterval`` in Sekunden.
    public static let pollIntervalRange: ClosedRange<Double> = 1...30

    public var pollInterval: Double?
    public var notificationsEnabled: Bool?
    public var showMenuBarExtra: Bool?
    public var playSounds: Bool?
    public var reduceMotion: Bool?
    /// `system`, `light` oder `dark`.
    public var appearance: String?
    public var autoConnect: Bool?
    public var imageDither: DitherAlgorithm?
    public var confirmDestructiveActions: Bool?
    public var developerMode: Bool?
    public var showDemoPrinter: Bool?
    /// `millimeters`, `inches` oder `dots`.
    public var measurementUnit: String?
    public var automaticNetworkDiscovery: Bool?

    public init(pollInterval: Double? = nil, notificationsEnabled: Bool? = nil, showMenuBarExtra: Bool? = nil,
                playSounds: Bool? = nil, reduceMotion: Bool? = nil, appearance: String? = nil,
                autoConnect: Bool? = nil, imageDither: DitherAlgorithm? = nil,
                confirmDestructiveActions: Bool? = nil, developerMode: Bool? = nil, showDemoPrinter: Bool? = nil,
                measurementUnit: String? = nil, automaticNetworkDiscovery: Bool? = nil) {
        self.pollInterval = pollInterval
        self.notificationsEnabled = notificationsEnabled
        self.showMenuBarExtra = showMenuBarExtra
        self.playSounds = playSounds
        self.reduceMotion = reduceMotion
        self.appearance = appearance
        self.autoConnect = autoConnect
        self.imageDither = imageDither
        self.confirmDestructiveActions = confirmDestructiveActions
        self.developerMode = developerMode
        self.showDemoPrinter = showDemoPrinter
        self.measurementUnit = measurementUnit
        self.automaticNetworkDiscovery = automaticNetworkDiscovery
    }

    /// Kein Wert erzwungen.
    public var isEmpty: Bool { self == ManagedAppPreferences() }

    /// Namen der erzwungenen Felder (Eigenschaftsnamen, sortiert) – z. B. für Schloss-Symbole.
    public var forcedKeys: [String] {
        var keys: [String] = []
        if pollInterval != nil { keys.append("pollInterval") }
        if notificationsEnabled != nil { keys.append("notificationsEnabled") }
        if showMenuBarExtra != nil { keys.append("showMenuBarExtra") }
        if playSounds != nil { keys.append("playSounds") }
        if reduceMotion != nil { keys.append("reduceMotion") }
        if appearance != nil { keys.append("appearance") }
        if autoConnect != nil { keys.append("autoConnect") }
        if imageDither != nil { keys.append("imageDither") }
        if confirmDestructiveActions != nil { keys.append("confirmDestructiveActions") }
        if developerMode != nil { keys.append("developerMode") }
        if showDemoPrinter != nil { keys.append("showDemoPrinter") }
        if measurementUnit != nil { keys.append("measurementUnit") }
        if automaticNetworkDiscovery != nil { keys.append("automaticNetworkDiscovery") }
        return keys.sorted()
    }
}

/// Einstellungen der Universal-Print-Brücke (`UniversalPrint`). `nil` = nicht angegeben.
public struct ManagedUniversalPrint: Equatable, Sendable, Codable {
    public static let defaultRedirectURI = "http://localhost"
    public static let defaultPollIntervalSeconds = 15
    public static let pollIntervalRange: ClosedRange<Int> = 5...300

    public var enabled: Bool?
    /// GUID oder Domäne (`contoso.onmicrosoft.com`).
    public var tenantID: String?
    /// GUID der App-Registrierung.
    public var clientID: String?
    public var redirectURI: String?
    /// 5…300 Sekunden.
    public var pollIntervalSeconds: Int?
    /// CUPS-Warteschlangen, die nach der Registrierung automatisch veröffentlicht werden.
    public var publishQueues: [String]?

    public init(enabled: Bool? = nil, tenantID: String? = nil, clientID: String? = nil, redirectURI: String? = nil,
                pollIntervalSeconds: Int? = nil, publishQueues: [String]? = nil) {
        self.enabled = enabled
        self.tenantID = tenantID
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.pollIntervalSeconds = pollIntervalSeconds
        self.publishQueues = publishQueues
    }

    public var effectiveEnabled: Bool { enabled ?? false }
    public var effectiveRedirectURI: String { redirectURI ?? Self.defaultRedirectURI }
    public var effectivePollIntervalSeconds: Int { pollIntervalSeconds ?? Self.defaultPollIntervalSeconds }
}

// MARK: - Meldungen

/// Meldung der Auswertung (deutsch), z. B. „Printers[2].LabelTypes[0].LabelSize: …“.
public struct ManagedIssue: Equatable, Hashable, Sendable, Codable {
    public enum Severity: String, Sendable, Codable, Comparable {
        case info, warning, error

        private var rank: Int {
            switch self {
            case .info: return 0
            case .warning: return 1
            case .error: return 2
            }
        }

        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }

        /// Deutsche Bezeichnung („Fehler“, „Warnung“, „Hinweis“).
        public var displayName: String {
            switch self {
            case .info: return "Hinweis"
            case .warning: return "Warnung"
            case .error: return "Fehler"
            }
        }
    }

    public var severity: Severity
    /// Ort in der Konfiguration, z. B. `Printers[0].Settings.Darkness` (leer = ganze Datei).
    public var path: String
    public var message: String

    public init(severity: Severity, path: String, message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    public static func error(_ path: String, _ message: String) -> ManagedIssue {
        ManagedIssue(severity: .error, path: path, message: message)
    }

    public static func warning(_ path: String, _ message: String) -> ManagedIssue {
        ManagedIssue(severity: .warning, path: path, message: message)
    }

    public static func info(_ path: String, _ message: String) -> ManagedIssue {
        ManagedIssue(severity: .info, path: path, message: message)
    }

    /// Einzeilige Darstellung: „Fehler – Printers[0].Host: …“.
    public var text: String { path.isEmpty ? "\(severity.displayName): \(message)" : "\(severity.displayName) – \(path): \(message)" }
}

/// Ergebnis von ``ManagedConfigurationParser``.
public struct ManagedParseResult: Equatable, Sendable {
    public var configuration: ManagedConfiguration
    public var issues: [ManagedIssue]

    public init(configuration: ManagedConfiguration, issues: [ManagedIssue]) {
        self.configuration = configuration
        self.issues = issues
    }

    public var hasErrors: Bool { issues.contains { $0.severity == .error } }

    /// Fehler, die die Druckerliste betreffen (`Printers…`, `DefaultPrintSettings…`, Lesefehler der
    /// Datei): `lwctl managed apply` wendet die Drucker dann nicht an.
    public var hasPrinterErrors: Bool {
        issues.contains { issue in
            issue.severity == .error
                && (issue.path.isEmpty || issue.path.hasPrefix("Printers") || issue.path.hasPrefix("DefaultPrintSettings")
                    || issue.path.hasPrefix("ConfigurationVersion"))
        }
    }
}
