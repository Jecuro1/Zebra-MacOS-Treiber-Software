import Foundation
import LabelWerkCore
import LabelWerkTransport

/// Liest die verwaltete Konfiguration (§A2) aus einem Dictionary (`UserDefaults` der App), aus
/// Property-List-Daten (auch im Intune-Format „Preference file“: nackte `<key>`/Wert-Paare) oder aus
/// der Datei des Gerätekanals.
///
/// Tolerant: Ein ungültiger Drucker entfällt mit einem Fehler, die übrigen gelten. Zahlen und
/// Wahrheitswerte werden auch als Text angenommen; Aufzählungswerte ohne Beachtung der
/// Groß-/Kleinschreibung (CUPS-Wert oder Swift-Rohwert). Unbekannte Schlüssel ergeben einen Hinweis.
public enum ManagedConfigurationParser {

    /// Fehler beim Lesen der Datei.
    public enum FileError: Error, LocalizedError, Equatable {
        /// Die Datei gibt es nicht (keine verwaltete Konfiguration).
        case notFound(String)
        /// Die Datei gehört nicht root oder ist für Gruppe/alle beschreibbar.
        case untrusted(path: String, reason: String)
        /// Die Datei ist nicht lesbar.
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .notFound(let path):
                return "Keine verwaltete Konfiguration: „\(path)“ existiert nicht."
            case .untrusted(let path, let reason):
                return "„\(path)“ wird nicht verwendet: \(reason) Verwaltete Einstellungen müssen root gehören "
                    + "und dürfen nur für root beschreibbar sein."
            case .unreadable(let path):
                return "„\(path)“ ist nicht lesbar."
            }
        }
    }

    // MARK: - Einstiegspunkte

    /// Liest eine Datei. `requireRootOwned` (Gerätedatei): nur, wenn sie root gehört und nicht für
    /// Gruppe oder alle beschreibbar ist.
    public static func parse(fileAt url: URL, requireRootOwned: Bool) throws -> ManagedParseResult {
        let path = url.path
        guard FileManager.default.fileExists(atPath: path) else { throw FileError.notFound(path) }
        if requireRootOwned, let reason = trustProblem(ofFileAt: path) {
            throw FileError.untrusted(path: path, reason: reason)
        }
        guard let data = FileManager.default.contents(atPath: path) else { throw FileError.unreadable(path) }
        return parse(plistData: data)
    }

    /// Grund, warum eine Gerätedatei nicht vertrauenswürdig ist (`nil` = in Ordnung).
    public static func trustProblem(ofFileAt path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "Die Dateirechte sind nicht lesbar."
        }
        if let type = attributes[.type] as? FileAttributeType, type != .typeRegular {
            return "Es ist keine gewöhnliche Datei."
        }
        let owner = (attributes[.ownerAccountID] as? NSNumber)?.intValue ?? (attributes[.ownerAccountID] as? Int) ?? -1
        if owner != 0 { return "Sie gehört nicht root (Besitzer \(owner))." }
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? (attributes[.posixPermissions] as? Int) ?? 0o777
        if mode & 0o022 != 0 {
            return "Sie ist für Gruppe oder alle beschreibbar (Rechte \(String(mode & 0o777, radix: 8)))."
        }
        return nil
    }

    /// Liest Property-List-Daten (XML oder binär). Gelingt das nicht, wird der Text als Intune-Fragment
    /// (nackte `<key>`/Wert-Paare) in `<plist><dict>…</dict></plist>` gehüllt erneut gelesen.
    public static func parse(plistData data: Data) -> ManagedParseResult {
        if let dictionary = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            return parse(dictionary)
        }
        if let wrapped = wrappedFragment(data),
           let dictionary = (try? PropertyListSerialization.propertyList(from: wrapped, format: nil)) as? [String: Any] {
            return parse(dictionary)
        }
        return ManagedParseResult(configuration: ManagedConfiguration(), issues: [
            .error("", "Die Datei ist keine gültige Property-List (weder vollständige plist noch Intune-Fragment aus <key>/Wert-Paaren)."),
        ])
    }

    /// Das Intune-Fragment als vollständige Property-List (`nil`, wenn es kein Text ist).
    public static func wrappedFragment(_ data: Data) -> Data? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // Eine XML-Deklaration bzw. ein DOCTYPE vor dem Fragment ist erlaubt.
        while text.hasPrefix("<?") || text.hasPrefix("<!DOCTYPE") {
            guard let end = text.range(of: ">") else { return nil }
            text = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix("<key>") else { return nil }
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
            + "<plist version=\"1.0\">\n<dict>\n" + text + "\n</dict>\n</plist>\n"
        return Data(xml.utf8)
    }

    /// Liest die Schlüssel der obersten Ebene.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    public static func parse(_ dictionary: [String: Any]) -> ManagedParseResult {
        var issues: [ManagedIssue] = []
        var config = ManagedConfiguration()
        let known = Set(ManagedConfiguration.reservedKeys)
        config.managedKeys = dictionary.keys.filter { known.contains($0) }.sorted()
        for key in dictionary.keys.sorted() where !known.contains(key) {
            if let match = ManagedConfiguration.reservedKeys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                issues.append(.warning(key, "Unbekannter Schlüssel – gemeint ist wohl „\(match)“ (Groß-/Kleinschreibung beachten). Er wird ignoriert."))
            } else {
                issues.append(.info(key, "Unbekannter Schlüssel – wird ignoriert."))
            }
        }

        // Schemaversion
        if let raw = dictionary["ConfigurationVersion"] {
            if let version = ManagedValue.int(raw), version >= 1 {
                config.schemaVersion = version
                if version > ManagedConfiguration.supportedSchemaVersion {
                    issues.append(.warning("ConfigurationVersion",
                                           "Version \(version) ist neuer als die unterstützte Version "
                                           + "\(ManagedConfiguration.supportedSchemaVersion) – die verwalteten Drucker bleiben "
                                           + "unverändert, bis LabelWerk aktualisiert ist. Andere bekannte Schlüssel gelten."))
                    config.keepsPreviousPrinters = true
                }
            } else {
                issues.append(.error("ConfigurationVersion", "Erwartet wird eine ganze Zahl ab 1."))
            }
        }
        if let raw = dictionary["ConfigurationRevision"] {
            if let text = ManagedValue.string(raw) {
                config.revision = text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                issues.append(.error("ConfigurationRevision", "Erwartet wird ein Text."))
            }
        }

        // Wahrheitswerte
        func flag(_ key: String) -> Bool? {
            guard let raw = dictionary[key] else { return nil }
            guard let value = ManagedValue.bool(raw) else {
                issues.append(.error(key, "Erwartet wird ein Wahrheitswert (true/false) – wird ignoriert."))
                return nil
            }
            return value
        }
        config.allowUserDiscoveryNetworks = flag("AllowUserDiscoveryNetworks")
        config.allowUserPrinters = flag("AllowUserPrinters")
        config.lockPrinterSettings = flag("LockPrinterSettings")
        config.updatesEnabled = flag("UpdatesEnabled")
        config.skipOnboarding = flag("SkipOnboarding")
        config.launchAtLogin = flag("LaunchAtLogin")

        if let raw = dictionary["DiscoveryNetworks"] {
            config.discoveryNetworks = parseNetworks(raw, path: "DiscoveryNetworks", issues: &issues)
        }
        if let raw = dictionary["HiddenFeatures"] {
            config.hiddenFeatures = parseFeatures(raw, issues: &issues)
        }
        if let raw = dictionary["AppPreferences"] {
            if let values = raw as? [String: Any] {
                config.appPreferences = parseAppPreferences(values, issues: &issues)
            } else {
                issues.append(.error("AppPreferences", "Erwartet wird ein Dictionary."))
            }
        }
        if let raw = dictionary["UniversalPrint"] {
            if let values = raw as? [String: Any] {
                config.universalPrint = parseUniversalPrint(values, issues: &issues)
            } else {
                issues.append(.error("UniversalPrint", "Erwartet wird ein Dictionary."))
            }
        }

        // Einstellungen und Drucker
        if let raw = dictionary["DefaultPrintSettings"] {
            if let values = raw as? [String: Any] {
                let (patch, found) = ManagedPrintSettings.patch(values, path: "DefaultPrintSettings")
                config.defaultSettingsKeys = patch
                issues += found
            } else {
                issues.append(.error("DefaultPrintSettings", "Erwartet wird ein Dictionary."))
            }
        }
        if let raw = dictionary["Printers"], !config.keepsPreviousPrinters {
            if let list = raw as? [Any] {
                config.printers = parsePrinters(list, defaults: config.defaultSettingsKeys,
                                                locked: config.lockPrinterSettings ?? true, issues: &issues)
            } else {
                issues.append(.error("Printers", "Erwartet wird eine Liste (Array) von Druckern – die verwalteten Drucker bleiben unverändert."))
                config.keepsPreviousPrinters = true
            }
        }
        return ManagedParseResult(configuration: config, issues: issues)
    }

    // MARK: - Netze, Funktionen, App, Universal Print

    static func parseNetworks(_ raw: Any, path: String, issues: inout [ManagedIssue]) -> [String] {
        var entries: [(String, String)] = []
        if let list = raw as? [Any] {
            for (index, item) in list.enumerated() {
                guard let text = ManagedValue.string(item) else {
                    issues.append(.error("\(path)[\(index)]", "Erwartet wird ein Text wie 10.62.13.0/24."))
                    continue
                }
                entries.append(("\(path)[\(index)]", text))
            }
        } else if let text = raw as? String {
            for (index, part) in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }).enumerated() {
                entries.append(("\(path)[\(index)]", String(part)))
            }
        } else {
            issues.append(.error(path, "Erwartet wird eine Liste von Netzen (z. B. 10.62.13.0/24)."))
            return []
        }
        var result: [String] = []
        for (here, text) in entries {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch DiscoveryNetworks.parse(value) {
            case .success:
                result.append(value)
            case .failure(let error):
                issues.append(.warning(here, "„\(value)“ ist kein gültiges Netz (\(networkMessage(error))) – wird ignoriert."))
            }
        }
        return DiscoveryNetworks.normalizedUserEntries(result)
    }

    static func networkMessage(_ error: DiscoveryNetworkError) -> String {
        switch error {
        case .empty: return "leer"
        case .invalidSyntax: return "erwartet z. B. 10.62.13.0/24 oder 10.62.13.1-10.62.13.254"
        case .invalidPrefix: return "ungültige Präfixlänge"
        case .reversedRange: return "Ende vor dem Anfang"
        case .reservedAddress: return "reservierte Adresse"
        }
    }

    static func parseFeatures(_ raw: Any, issues: inout [ManagedIssue]) -> Set<ManagedFeature> {
        guard let list = raw as? [Any] else {
            issues.append(.error("HiddenFeatures", "Erwartet wird eine Liste, z. B. [firmware, terminal]."))
            return []
        }
        var result = Set<ManagedFeature>()
        for (index, item) in list.enumerated() {
            guard let text = ManagedValue.string(item), let feature = ManagedFeature(managedValue: text) else {
                issues.append(.warning("HiddenFeatures[\(index)]",
                                       "Unbekannte Funktion „\(ManagedValue.describe(item))“ – wird ignoriert (erlaubt: "
                                       + ManagedFeature.allCases.map(\.rawValue).joined(separator: ", ") + ")."))
                continue
            }
            result.insert(feature)
        }
        return result
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func parseAppPreferences(_ values: [String: Any], issues: inout [ManagedIssue]) -> ManagedAppPreferences {
        var prefs = ManagedAppPreferences()
        let boolKeys = ["notificationsEnabled", "showMenuBarExtra", "playSounds", "reduceMotion", "autoConnect",
                        "confirmDestructiveActions", "developerMode", "showDemoPrinter", "automaticNetworkDiscovery"]
        let allKeys = boolKeys + ["pollInterval", "appearance", "imageDither", "measurementUnit"]
        for key in values.keys.sorted() {
            guard let raw = values[key] else { continue }
            let path = "AppPreferences." + key
            guard let name = allKeys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) else {
                issues.append(.warning(path, "Unbekannte App-Einstellung – wird ignoriert (erlaubt: \(allKeys.sorted().joined(separator: ", ")))."))
                continue
            }
            if boolKeys.contains(name) {
                guard let value = ManagedValue.bool(raw) else {
                    issues.append(.error(path, "Erwartet wird ein Wahrheitswert (true/false)."))
                    continue
                }
                switch name {
                case "notificationsEnabled": prefs.notificationsEnabled = value
                case "showMenuBarExtra": prefs.showMenuBarExtra = value
                case "playSounds": prefs.playSounds = value
                case "reduceMotion": prefs.reduceMotion = value
                case "autoConnect": prefs.autoConnect = value
                case "confirmDestructiveActions": prefs.confirmDestructiveActions = value
                case "developerMode": prefs.developerMode = value
                case "showDemoPrinter": prefs.showDemoPrinter = value
                default: prefs.automaticNetworkDiscovery = value
                }
                continue
            }
            switch name {
            case "pollInterval":
                guard let value = ManagedValue.double(raw) else {
                    issues.append(.error(path, "Erwartet wird eine Zahl (Sekunden)."))
                    continue
                }
                let range = ManagedAppPreferences.pollIntervalRange
                let clamped = min(max(value, range.lowerBound), range.upperBound)
                if clamped != value {
                    issues.append(.warning(path, "\(LabelSizing.format(value)) s liegt außerhalb von "
                                           + "\(Int(range.lowerBound))…\(Int(range.upperBound)) s – verwendet wird \(LabelSizing.format(clamped)) s."))
                }
                prefs.pollInterval = clamped
            case "appearance":
                guard let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespaces).lowercased(),
                      ManagedAppPreferences.appearanceValues.contains(text) else {
                    issues.append(.error(path, "Ungültiger Wert (erlaubt: system, light, dark)."))
                    continue
                }
                prefs.appearance = text
            case "imageDither":
                guard let text = ManagedValue.string(raw),
                      let value = DitherAlgorithm(cupsValue: text)
                        ?? DitherAlgorithm.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(text) == .orderedSame }) else {
                    issues.append(.error(path, "Ungültiger Wert (erlaubt: "
                                         + DitherAlgorithm.allCases.map(\.rawValue).joined(separator: ", ") + ")."))
                    continue
                }
                prefs.imageDither = value
            default: // measurementUnit
                guard let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespaces).lowercased(),
                      ManagedAppPreferences.measurementUnitValues.contains(text) else {
                    issues.append(.error(path, "Ungültiger Wert (erlaubt: millimeters, inches, dots)."))
                    continue
                }
                prefs.measurementUnit = text
            }
        }
        return prefs
    }

    static func parseUniversalPrint(_ values: [String: Any], issues: inout [ManagedIssue]) -> ManagedUniversalPrint {
        var up = ManagedUniversalPrint()
        let keys = ["Enabled", "TenantID", "ClientID", "RedirectURI", "PollIntervalSeconds", "PublishQueues"]
        for key in values.keys.sorted() {
            guard let raw = values[key] else { continue }
            let path = "UniversalPrint." + key
            guard let name = keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) else {
                issues.append(.warning(path, "Unbekannter Schlüssel – wird ignoriert (erlaubt: \(keys.joined(separator: ", ")))."))
                continue
            }
            switch name {
            case "Enabled":
                if let value = ManagedValue.bool(raw) { up.enabled = value } else {
                    issues.append(.error(path, "Erwartet wird ein Wahrheitswert (true/false)."))
                }
            case "TenantID":
                guard let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      isGUID(text) || isTenantDomain(text) else {
                    issues.append(.error(path, "Erwartet wird die Mandanten-ID (GUID) oder die Domäne, z. B. contoso.onmicrosoft.com."))
                    continue
                }
                up.tenantID = text
            case "ClientID":
                guard let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines), isGUID(text) else {
                    issues.append(.error(path, "Erwartet wird die Anwendungs-ID (GUID) der App-Registrierung."))
                    continue
                }
                up.clientID = text
            case "RedirectURI":
                guard let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let url = URL(string: text), url.scheme != nil else {
                    issues.append(.error(path, "Erwartet wird eine URI, z. B. http://localhost."))
                    continue
                }
                up.redirectURI = text
            case "PollIntervalSeconds":
                guard let value = ManagedValue.int(raw) else {
                    issues.append(.error(path, "Erwartet wird eine ganze Zahl (Sekunden)."))
                    continue
                }
                let range = ManagedUniversalPrint.pollIntervalRange
                let clamped = min(max(value, range.lowerBound), range.upperBound)
                if clamped != value {
                    issues.append(.warning(path, "\(value) liegt außerhalb von \(range.lowerBound)…\(range.upperBound) – verwendet wird \(clamped)."))
                }
                up.pollIntervalSeconds = clamped
            default: // PublishQueues
                guard let list = raw as? [Any] else {
                    issues.append(.error(path, "Erwartet wird eine Liste von Warteschlangennamen."))
                    continue
                }
                var queues: [String] = []
                for (index, item) in list.enumerated() {
                    guard let text = ManagedValue.string(item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          LabelTypeQueueNaming.isValidQueueName(text) else {
                        issues.append(.warning("\(path)[\(index)]", "Kein gültiger Warteschlangenname – wird ignoriert."))
                        continue
                    }
                    if !queues.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) { queues.append(text) }
                }
                up.publishQueues = queues
            }
        }
        return up
    }

    /// GUID `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`.
    public static func isGUID(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// Domäne wie `contoso.onmicrosoft.com`.
    static func isTenantDomain(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-")
            }
        }
    }

    /// Hostname, IPv4- oder IPv6-Adresse ohne Zeichen, die in einer Geräte-URI stören würden (wie
    /// `lwctl install`).
    public static func isValidHost(_ host: String) -> Bool {
        !host.isEmpty && host.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "-._:".unicodeScalars.contains(scalar))
        }
    }

    // MARK: - Drucker

    static let printerKeys = ["ID", "Name", "Host", "Port", "Model", "DPI", "Language", "Location", "QueueName", "Stock",
                              "LabelSize", "Settings", "LabelTypes", "Default", "Locked", "UniversalPrint"]
    static let labelTypeKeys = ["ID", "Name", "Stock", "LabelSize", "Overrides", "QueueName"]
    /// Standardformat ohne Katalogmodell.
    static let genericDefaultStock = "w4h6in"

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    static func parsePrinters(_ list: [Any], defaults: ManagedSettingsPatch?, locked lockDefault: Bool,
                              issues: inout [ManagedIssue]) -> [ManagedPrinter] {
        var printers: [ManagedPrinter] = []
        var takenQueues: [String: String] = [:]   // klein → Ort
        var defaultPath: String?
        for (index, item) in list.enumerated() {
            let path = "Printers[\(index)]"
            guard let entry = item as? [String: Any] else {
                issues.append(.error(path, "Erwartet wird ein Dictionary – der Eintrag wird ignoriert."))
                continue
            }
            var printerIssues: [ManagedIssue] = []
            var invalid = false
            func fail(_ key: String, _ message: String) {
                printerIssues.append(.error(key.isEmpty ? path : "\(path).\(key)", message))
                invalid = true
            }
            warnUnknownKeys(entry, allowed: printerKeys, path: path, issues: &printerIssues)

            // ID
            let id = entry["ID"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if entry["ID"] == nil {
                fail("ID", "Pflichtfeld fehlt – der Drucker wird ignoriert.")
            } else if !ManagedIdentity.isValidManagedID(id) {
                fail("ID", "„\(id)“ ist ungültig (1–64 Zeichen: A–Z a–z 0–9 . _ -) – der Drucker wird ignoriert.")
            } else if let other = printers.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
                fail("ID", "„\(id)“ ist doppelt (wie „\(other.id)“) – der Drucker wird ignoriert.")
            }
            // Name
            let name = entry["Name"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if name.isEmpty { fail("Name", "Pflichtfeld fehlt oder ist leer – der Drucker wird ignoriert.") }
            // Host
            var host = entry["Host"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
            if entry["Host"] == nil {
                fail("Host", "Pflichtfeld fehlt – der Drucker wird ignoriert.")
            } else if !isValidHost(host) {
                fail("Host", "„\(host)“ ist keine gültige Adresse (IPv4, IPv6 oder Hostname) – der Drucker wird ignoriert.")
            }
            // Port
            var port = QueueAdoption.rawPort
            if let raw = entry["Port"] {
                if let value = ManagedValue.int(raw), (1...65_535).contains(value) {
                    port = value
                } else {
                    fail("Port", "Erwartet wird eine ganze Zahl von 1 bis 65535 – der Drucker wird ignoriert.")
                }
            }
            // Modell, Auflösung, Sprache
            var model: PrinterModel?
            let rawModel = entry["Model"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if entry["Model"] == nil || rawModel.isEmpty {
                fail("Model", "Pflichtfeld fehlt (Kennung aus „lwctl models“, z. B. zd421t, oder generic) – der Drucker wird ignoriert.")
            } else if rawModel.lowercased() == "auto" {
                fail("Model", "„auto“ wird nicht unterstützt (verwaltete Drucker werden ohne Verbindung eingerichtet) – "
                     + "bitte das Modell angeben (lwctl models) oder generic.")
            } else if rawModel.lowercased() != "generic" {
                model = ModelCatalog.shared.model(id: rawModel.lowercased())
                if model == nil { fail("Model", "Unbekanntes Modell „\(rawModel)“ (Liste: lwctl models; oder generic) – der Drucker wird ignoriert.") }
            }
            var resolution: Resolution?
            if let raw = entry["DPI"] {
                if let dpi = ManagedValue.int(raw), let value = Resolution(dpi: dpi) {
                    resolution = value
                    if let model, !model.supportedResolutions.contains(value) {
                        fail("DPI", "\(model.displayName) gibt es nicht mit \(dpi) dpi (verfügbar: "
                             + model.resolutions.map(String.init).joined(separator: ", ") + ") – der Drucker wird ignoriert.")
                    }
                } else {
                    fail("DPI", "Erwartet wird 152, 203, 300 oder 600 – der Drucker wird ignoriert.")
                }
            }
            var language: PrinterLanguage?
            if let raw = entry["Language"] {
                if let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let value = PrinterLanguage(rawValue: text.lowercased()) ?? PrinterLanguage(cupsValue: text) {
                    language = value
                    if let model, !model.languages.contains(value) {
                        fail("Language", "\(model.displayName) unterstützt \(value.displayName) nicht (verfügbar: "
                             + model.languages.map(\.displayName).joined(separator: ", ") + ") – der Drucker wird ignoriert.")
                    }
                } else {
                    fail("Language", "Erwartet wird zpl, epl oder cpcl – der Drucker wird ignoriert.")
                }
            }
            let finalResolution = resolution ?? model.map(defaultResolution(of:)) ?? .dpi203
            let finalLanguage = language ?? model?.defaultLanguage ?? .zpl
            // Standort
            var location: String?
            if let raw = entry["Location"] {
                if let text = ManagedValue.string(raw) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    location = trimmed.isEmpty ? nil : trimmed
                } else {
                    printerIssues.append(.warning("\(path).Location", "Erwartet wird ein Text – wird ignoriert."))
                }
            }
            // Warteschlange
            var queueName = ManagedIdentity.isValidManagedID(id) ? ManagedIdentity.defaultQueueName(managedID: id) : ""
            if let raw = entry["QueueName"] {
                let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if text.isEmpty {
                    fail("QueueName", "Erwartet wird ein nicht leerer Text – der Drucker wird ignoriert.")
                } else {
                    queueName = ManagedIdentity.sanitizedQueueName(text)
                    if queueName != text {
                        printerIssues.append(.warning("\(path).QueueName", "„\(text)“ → „\(queueName)“ (CUPS erlaubt keine Leer- und Sonderzeichen)."))
                    }
                }
            }
            // Etikettenformat
            var stock: ManagedStockRef = .catalog(model?.defaultStock ?? genericDefaultStock)
            var stockIsExplicit = false
            if let parsed = parseStock(entry, path: path, model: model, issues: &printerIssues, invalid: &invalid) {
                stock = parsed
                stockIsExplicit = true
            }
            // Einstellungen
            var printerPatch: ManagedSettingsPatch?
            if let raw = entry["Settings"] {
                if let values = raw as? [String: Any] {
                    let (patch, found) = ManagedPrintSettings.patch(values, path: "\(path).Settings")
                    printerPatch = patch
                    printerIssues += found
                } else {
                    printerIssues.append(.error("\(path).Settings", "Erwartet wird ein Dictionary – wird ignoriert."))
                }
            }
            let settings = ManagedPrintSettings.resolve(defaults: defaults, printer: printerPatch)
            // Schalter
            func flag(_ key: String) -> Bool? {
                guard let raw = entry[key] else { return nil }
                guard let value = ManagedValue.bool(raw) else {
                    printerIssues.append(.error("\(path).\(key)", "Erwartet wird ein Wahrheitswert (true/false) – wird ignoriert."))
                    return nil
                }
                return value
            }
            var isDefault = flag("Default") ?? false
            let isLocked = flag("Locked") ?? lockDefault
            let publish = flag("UniversalPrint") ?? false

            // Etikettentypen
            var labelTypes: [ManagedLabelType] = []
            if let raw = entry["LabelTypes"] {
                if let list = raw as? [Any] {
                    labelTypes = parseLabelTypes(list, path: "\(path).LabelTypes", model: model, issues: &printerIssues)
                } else {
                    printerIssues.append(.error("\(path).LabelTypes", "Erwartet wird eine Liste – wird ignoriert."))
                }
            }

            if invalid {
                issues += printerIssues
                continue
            }
            // Eindeutige Warteschlangen (Drucker und Etikettentypen, ohne Groß-/Kleinschreibung).
            if let other = takenQueues[queueName.lowercased()] {
                printerIssues.append(.error("\(path).QueueName", "Die Warteschlange „\(queueName)“ ist schon \(other) vergeben – der Drucker wird ignoriert."))
                issues += printerIssues
                continue
            }
            var acceptedTypes: [ManagedLabelType] = []
            var localQueues: [String: String] = [queueName.lowercased(): path]
            for (typeIndex, type) in labelTypes.enumerated() {
                let typeQueue = ManagedIdentity.labelTypeQueueName(printerQueue: queueName, type: type)
                let typePath = "\(path).LabelTypes[\(labelTypeIndex(type, in: entry) ?? typeIndex)]"
                if let other = takenQueues[typeQueue.lowercased()] ?? localQueues[typeQueue.lowercased()] {
                    printerIssues.append(.error("\(typePath).QueueName", "Die Warteschlange „\(typeQueue)“ ist schon \(other) vergeben – der Etikettentyp wird ignoriert."))
                    continue
                }
                localQueues[typeQueue.lowercased()] = typePath
                acceptedTypes.append(type)
            }
            if isDefault {
                if let defaultPath {
                    printerIssues.append(.error("\(path).Default", "Nur ein Drucker darf Standarddrucker sein (schon \(defaultPath)) – hier ignoriert."))
                    isDefault = false
                } else {
                    defaultPath = path
                }
            }
            for (key, value) in localQueues { takenQueues[key] = value }
            issues += printerIssues
            printers.append(ManagedPrinter(
                id: id, name: name, host: host, port: port, modelID: model?.id, resolution: finalResolution,
                language: finalLanguage, location: location, queueName: queueName, stock: stock,
                stockIsExplicit: stockIsExplicit, settings: settings, labelTypes: acceptedTypes, isDefault: isDefault,
                isLocked: isLocked, publishToUniversalPrint: publish))
        }
        return printers
    }

    /// Ursprünglicher Index eines Etikettentyps in der Liste (für Meldungen nach dem Aussortieren).
    private static func labelTypeIndex(_ type: ManagedLabelType, in entry: [String: Any]) -> Int? {
        guard let list = entry["LabelTypes"] as? [Any] else { return nil }
        return list.firstIndex { item in
            guard let dict = item as? [String: Any], let id = dict["ID"].flatMap(ManagedValue.string) else { return false }
            return id.trimmingCharacters(in: .whitespacesAndNewlines) == type.id
        }
    }

    static func defaultResolution(of model: PrinterModel) -> Resolution {
        model.supportedResolutions.contains(.dpi203) ? .dpi203 : (model.supportedResolutions.first ?? .dpi203)
    }

    static func warnUnknownKeys(_ entry: [String: Any], allowed: [String], path: String, issues: inout [ManagedIssue]) {
        for key in entry.keys.sorted() where !allowed.contains(key) {
            if let match = allowed.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                issues.append(.warning("\(path).\(key)", "Unbekannter Schlüssel – gemeint ist wohl „\(match)“ (Groß-/Kleinschreibung beachten). Er wird ignoriert."))
            } else {
                issues.append(.warning("\(path).\(key)", "Unbekannter Schlüssel – wird ignoriert."))
            }
        }
    }

    /// `Stock` bzw. `LabelSize` (`nil`, wenn keines angegeben ist).
    static func parseStock(_ entry: [String: Any], path: String, model: PrinterModel?, issues: inout [ManagedIssue],
                           invalid: inout Bool) -> ManagedStockRef? {
        let rawStock = entry["Stock"]
        let rawSize = entry["LabelSize"]
        if rawStock != nil, rawSize != nil {
            issues.append(.error("\(path).LabelSize", "„Stock“ und „LabelSize“ schließen sich aus – bitte nur eines angeben."))
            invalid = true
            return nil
        }
        var result: ManagedStockRef?
        var stock: LabelStock?
        if let rawStock {
            let id = ManagedValue.string(rawStock)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let found = ModelCatalog.shared.stock(id: id) else {
                issues.append(.error("\(path).Stock", "Unbekanntes Etikettenformat „\(id)“ (Liste: lwctl stocks)."))
                invalid = true
                return nil
            }
            stock = found
            result = .catalog(found.id)
        } else if let rawSize {
            let text = ManagedValue.string(rawSize) ?? ""
            guard let size = LabelSizing.parseSize(text) else {
                issues.append(.error("\(path).LabelSize", "Ungültige Etikettengröße „\(text)“ (Beispiele: 104x76.2mm, 4x3in)."))
                invalid = true
                return nil
            }
            guard size.widthMM >= LabelSizing.minimumWidthMM, size.heightMM >= LabelSizing.minimumHeightMM else {
                issues.append(.error("\(path).LabelSize", "Etiketten müssen mindestens \(LabelSizing.format(LabelSizing.minimumWidthMM)) mm breit "
                                     + "und \(LabelSizing.format(LabelSizing.minimumHeightMM)) mm hoch sein („\(text)“)."))
                invalid = true
                return nil
            }
            let ref = ManagedStockRef.custom(widthMM: size.widthMM, heightMM: size.heightMM)
            stock = ref.labelStock()
            result = ref
        }
        if let stock, let model, stock.id != model.defaultStock {
            let limits = LabelSizing.Limits(model: model)
            if !limits.contains(widthMM: stock.widthMM, heightMM: stock.heightMM) {
                let key = rawStock != nil ? "Stock" : "LabelSize"
                issues.append(.warning("\(path).\(key)", "\(LabelSizing.sizeText(widthMM: stock.widthMM, heightMM: stock.heightMM)) passt nicht auf "
                                       + "\(model.displayName) (Druckbreite \(LabelSizing.format(model.printWidthMM)) mm, Etiketten bis "
                                       + "\(LabelSizing.format(model.maxLabelLengthMM)) mm) – die Warteschlange kann nicht angelegt werden."))
            }
        }
        return result
    }

    // swiftlint:disable:next function_body_length
    static func parseLabelTypes(_ list: [Any], path: String, model: PrinterModel?,
                                issues: inout [ManagedIssue]) -> [ManagedLabelType] {
        var types: [ManagedLabelType] = []
        for (index, item) in list.enumerated() {
            let here = "\(path)[\(index)]"
            guard let entry = item as? [String: Any] else {
                issues.append(.error(here, "Erwartet wird ein Dictionary – der Etikettentyp wird ignoriert."))
                continue
            }
            warnUnknownKeys(entry, allowed: labelTypeKeys, path: here, issues: &issues)
            var invalid = false
            let id = entry["ID"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !ManagedIdentity.isValidManagedID(id) {
                issues.append(.error("\(here).ID", entry["ID"] == nil ? "Pflichtfeld fehlt – der Etikettentyp wird ignoriert."
                                     : "„\(id)“ ist ungültig (1–64 Zeichen: A–Z a–z 0–9 . _ -) – der Etikettentyp wird ignoriert."))
                invalid = true
            } else if types.contains(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
                issues.append(.error("\(here).ID", "„\(id)“ ist bei diesem Drucker doppelt – der Etikettentyp wird ignoriert."))
                invalid = true
            }
            let name = entry["Name"].flatMap(ManagedValue.string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if name.isEmpty {
                issues.append(.error("\(here).Name", "Pflichtfeld fehlt oder ist leer – der Etikettentyp wird ignoriert."))
                invalid = true
            }
            let stock = parseStock(entry, path: here, model: model, issues: &issues, invalid: &invalid)
            if stock == nil, !invalid {
                issues.append(.error("\(here).LabelSize", "„Stock“ oder „LabelSize“ fehlt – der Etikettentyp wird ignoriert."))
                invalid = true
            }
            var overrides = LabelTypeOverrides()
            if let raw = entry["Overrides"] {
                if let values = raw as? [String: Any] {
                    overrides = parseOverrides(values, path: "\(here).Overrides", issues: &issues)
                } else {
                    issues.append(.error("\(here).Overrides", "Erwartet wird ein Dictionary – wird ignoriert."))
                }
            }
            var queueName: String?
            if let raw = entry["QueueName"] {
                let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if text.isEmpty {
                    issues.append(.error("\(here).QueueName", "Erwartet wird ein nicht leerer Text – der Etikettentyp wird ignoriert."))
                    invalid = true
                } else {
                    let sanitized = ManagedIdentity.sanitizedQueueName(text)
                    if sanitized != text {
                        issues.append(.warning("\(here).QueueName", "„\(text)“ → „\(sanitized)“ (CUPS erlaubt keine Leer- und Sonderzeichen)."))
                    }
                    queueName = sanitized
                }
            }
            guard !invalid, let stock else { continue }
            types.append(ManagedLabelType(id: id, name: name, stock: stock, overrides: overrides, queueName: queueName))
        }
        return types
    }

    /// `Overrides` mit den Namen von `LabelTypeOverrides` (ohne Groß-/Kleinschreibung).
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func parseOverrides(_ values: [String: Any], path: String, issues: inout [ManagedIssue]) -> LabelTypeOverrides {
        var o = LabelTypeOverrides()
        let keys = ["rotation", "darkness", "speed", "mediaTracking", "mediaType", "printMode", "labelTop", "labelLeft",
                    "tearOffAdjust", "mirror", "negative", "fitToLabel"]
        func number(_ raw: Any, _ here: String, _ range: ClosedRange<Int>) -> Int? {
            guard let value = ManagedValue.int(raw) else {
                issues.append(.error(here, "Erwartet wird eine ganze Zahl (\(range.lowerBound)…\(range.upperBound)) – wird ignoriert."))
                return nil
            }
            let clamped = min(max(value, range.lowerBound), range.upperBound)
            if clamped != value {
                issues.append(.warning(here, "\(value) liegt außerhalb von \(range.lowerBound)…\(range.upperBound) – verwendet wird \(clamped)."))
            }
            return clamped
        }
        func choice<T: CaseIterable & RawRepresentable>(_ raw: Any, _ here: String, _ type: T.Type,
                                                        _ cupsValue: (T) -> String) -> T? where T.RawValue == String {
            let text = ManagedValue.string(raw)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if let match = T.allCases.first(where: { cupsValue($0).lowercased() == text || $0.rawValue.lowercased() == text }) {
                return match
            }
            issues.append(.error(here, "Ungültiger Wert „\(ManagedValue.describe(raw))“ (erlaubt: "
                                 + T.allCases.map(cupsValue).joined(separator: ", ") + ") – wird ignoriert."))
            return nil
        }
        func flag(_ raw: Any, _ here: String) -> Bool? {
            guard let value = ManagedValue.bool(raw) else {
                issues.append(.error(here, "Erwartet wird ein Wahrheitswert (true/false) – wird ignoriert."))
                return nil
            }
            return value
        }
        for key in values.keys.sorted() {
            guard let raw = values[key] else { continue }
            let here = "\(path).\(key)"
            guard let name = keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) else {
                issues.append(.warning(here, "Unbekannte Abweichung – wird ignoriert (erlaubt: \(keys.joined(separator: ", ")))."))
                continue
            }
            switch name {
            case "rotation":
                if let value = ManagedValue.int(raw), let rotation = PrintRotation(rawValue: value) {
                    o.rotation = rotation
                } else {
                    issues.append(.error(here, "Erwartet wird 0, 90, 180 oder 270 – wird ignoriert."))
                }
            case "darkness": o.darkness = number(raw, here, 0...30)
            case "speed": o.speed = number(raw, here, 1...14)
            case "mediaTracking": o.mediaTracking = choice(raw, here, MediaTracking.self, \.cupsValue)
            case "mediaType": o.mediaType = choice(raw, here, MediaType.self, \.cupsValue)
            case "printMode": o.printMode = choice(raw, here, PrintMode.self, \.cupsValue)
            case "labelTop": o.labelTop = number(raw, here, -120...120)
            case "labelLeft": o.labelLeft = number(raw, here, -9999...9999)
            case "tearOffAdjust": o.tearOffAdjust = number(raw, here, -120...120)
            case "mirror": o.mirror = flag(raw, here)
            case "negative": o.negative = flag(raw, here)
            default: o.fitToLabel = choice(raw, here, LabelFitMode.self, \.cupsValue)
            }
        }
        return o
    }
}
