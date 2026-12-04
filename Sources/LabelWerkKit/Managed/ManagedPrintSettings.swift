import Foundation
import LabelWerkCore

/// Teil-Einstellungen aus einem verwalteten Einstellungs-Dictionary (`DefaultPrintSettings`,
/// `Printers[].Settings`), als CUPS-Optionen – mit genau der Bedeutung von
/// `PrintSettings(cupsOptions:)` und dem C-Filter.
public struct ManagedSettingsPatch: Equatable, Sendable, Codable {
    /// Aus den Anzeigenamen (`Darkness`, `Speed` …) abgeleitete CUPS-Optionen (`lwDarkness` …).
    public var options: [String: String]
    /// `CUPSOptions`: Expertenwerte, gelten nach ``options``.
    public var passthrough: [String: String]
    /// `ResumeAfterError` (Warteschlange: `labelwerk://` statt `socket://`).
    public var resumeAfterError: Bool?
    /// `ReprintAfterError` (0…99).
    public var reprintAfterError: Int?

    public init(options: [String: String] = [:], passthrough: [String: String] = [:],
                resumeAfterError: Bool? = nil, reprintAfterError: Int? = nil) {
        self.options = options
        self.passthrough = passthrough
        self.resumeAfterError = resumeAfterError
        self.reprintAfterError = reprintAfterError
    }

    public var isEmpty: Bool { self == ManagedSettingsPatch() }

    /// `settings` mit diesen Werten: `cupsOptions()` → ``options`` → ``passthrough`` →
    /// `PrintSettings(cupsOptions:)` (begrenzt), dazu `resumeAfterError`/`reprintAfterError`.
    public func applied(to settings: PrintSettings) -> PrintSettings {
        guard !isEmpty else { return settings }
        var o = settings.cupsOptions()
        for (key, value) in options { o[key] = value }
        for (key, value) in passthrough { o[key] = value }
        var result = PrintSettings(cupsOptions: o)
        result.resumeAfterError = resumeAfterError ?? settings.resumeAfterError
        result.reprintAfterError = min(max(reprintAfterError ?? settings.reprintAfterError, 0), PrintSettings.maxReprintAfterError)
        return result
    }
}

/// Anzeigenamen der verwalteten Einstellungen (§A2.2) und ihre Abbildung auf CUPS-Optionen.
public enum ManagedPrintSettings {

    /// Art eines Werts.
    enum Kind {
        /// Ganzzahl oder `"Default"` (= Druckerwert).
        case intOrDefault(ClosedRange<Int>)
        /// Ganzzahl.
        case int(ClosedRange<Int>)
        case bool
        /// Aufzählung: Kleinbuchstaben-Schreibweisen → CUPS-Wert.
        case choice([String: String])
        /// Klartext-Rohbefehle (intern Base64url).
        case commands
    }

    struct Entry {
        let key: String
        let option: String
        let kind: Kind
    }

    /// Erlaubte Schreibweisen einer Aufzählung: CUPS-Wert und Swift-Rohwert (ohne Groß-/Kleinschreibung),
    /// optional `Default`.
    static func choices<T: CaseIterable & RawRepresentable>(_ type: T.Type, default allowsDefault: Bool,
                                                           _ cupsValue: (T) -> String) -> [String: String]
        where T.RawValue == String {
        var map: [String: String] = [:]
        for value in T.allCases {
            map[cupsValue(value).lowercased()] = cupsValue(value)
            map[value.rawValue.lowercased()] = cupsValue(value)
        }
        if allowsDefault { map[CUPSOptionName.defaultValue.lowercased()] = CUPSOptionName.defaultValue }
        return map
    }

    /// Tabelle §A2.2 (ohne `ResumeAfterError`, `ReprintAfterError`, `CUPSOptions`).
    static let entries: [Entry] = {
        let feed = choices(MediaFeedAction.self, default: true, \.cupsValue)
        return [
            Entry(key: "Darkness", option: CUPSOptionName.darkness, kind: .intOrDefault(0...30)),
            Entry(key: "Speed", option: CUPSOptionName.speed, kind: .intOrDefault(1...14)),
            Entry(key: "MediaType", option: CUPSOptionName.mediaType,
                  kind: .choice(choices(MediaType.self, default: true, \.cupsValue))),
            Entry(key: "MediaTracking", option: CUPSOptionName.tracking,
                  kind: .choice(choices(MediaTracking.self, default: true, \.cupsValue))),
            Entry(key: "PrintMode", option: CUPSOptionName.printMode,
                  kind: .choice(choices(PrintMode.self, default: true, \.cupsValue))),
            Entry(key: "LabelTop", option: CUPSOptionName.labelTop, kind: .intOrDefault(-120...120)),
            Entry(key: "LabelLeft", option: CUPSOptionName.labelLeft, kind: .intOrDefault(-9999...9999)),
            Entry(key: "TearOff", option: CUPSOptionName.tearOff, kind: .intOrDefault(-120...120)),
            Entry(key: "Backfeed", option: CUPSOptionName.backfeed,
                  kind: .choice(choices(BackfeedMode.self, default: true, \.cupsValue))),
            Entry(key: "Rotation", option: CUPSOptionName.rotation,
                  kind: .choice(["0": "0", "90": "90", "180": "180", "270": "270"])),
            Entry(key: "Mirror", option: CUPSOptionName.mirror, kind: .bool),
            Entry(key: "Negative", option: CUPSOptionName.negative, kind: .bool),
            Entry(key: "CalibrateBeforeJob", option: CUPSOptionName.calibrate, kind: .bool),
            Entry(key: "SaveToPrinter", option: CUPSOptionName.saveSettings, kind: .bool),
            Entry(key: "SkipBlankLabels", option: CUPSOptionName.skipBlank, kind: .bool),
            Entry(key: "CancelJobsBeforePrint", option: CUPSOptionName.cancelBefore, kind: .bool),
            Entry(key: "StopAtLastElement", option: CUPSOptionName.stopAtLast, kind: .bool),
            Entry(key: "Dither", option: CUPSOptionName.dither,
                  kind: .choice(choices(DitherAlgorithm.self, default: false, \.cupsValue))),
            Entry(key: "Threshold", option: CUPSOptionName.threshold, kind: .int(1...254)),
            Entry(key: "Compression", option: CUPSOptionName.compression,
                  kind: .choice(choices(GraphicCompression.self, default: false, \.cupsValue))),
            Entry(key: "CutEvery", option: CUPSOptionName.cutEvery, kind: .int(0...9999)),
            Entry(key: "PauseEvery", option: CUPSOptionName.pauseEvery, kind: .int(0...9999)),
            Entry(key: "StopOffset", option: CUPSOptionName.stopOffset, kind: .int(0...32_000)),
            Entry(key: "CancelDelayMs", option: CUPSOptionName.cancelDelay, kind: .int(0...10_000)),
            Entry(key: "MarkOffset", option: CUPSOptionName.markOffset, kind: .intOrDefault(-80...283)),
            Entry(key: "FitToLabel", option: CUPSOptionName.fitToLabel,
                  kind: .choice(choices(LabelFitMode.self, default: false, \.cupsValue))),
            Entry(key: "RTC", option: CUPSOptionName.rtc,
                  kind: .choice(choices(RTCUpdate.self, default: true, \.cupsValue))),
            Entry(key: "PowerUpAction", option: CUPSOptionName.powerUpAction, kind: .choice(feed)),
            Entry(key: "HeadCloseAction", option: CUPSOptionName.headCloseAction, kind: .choice(feed)),
            Entry(key: "StartCommands", option: CUPSOptionName.startCommands, kind: .commands),
            Entry(key: "EndCommands", option: CUPSOptionName.endCommands, kind: .commands),
            Entry(key: "LabelStartCommands", option: CUPSOptionName.labelStartCommands, kind: .commands),
            Entry(key: "LabelEndCommands", option: CUPSOptionName.labelEndCommands, kind: .commands),
        ]
    }()

    /// Weitere Schlüssel des Einstellungs-Dictionarys.
    public static let resumeKey = "ResumeAfterError"
    public static let reprintKey = "ReprintAfterError"
    public static let passthroughKey = "CUPSOptions"

    /// Alle erlaubten Schlüssel (für Hinweise und die Dokumentation).
    public static var keys: [String] { entries.map(\.key) + [resumeKey, reprintKey, passthroughKey] }

    /// Bereich ganzzahliger CUPS-Optionen (für Warnungen bei `CUPSOptions`).
    static let ranges: [String: ClosedRange<Int>] = {
        var map: [String: ClosedRange<Int>] = [:]
        for entry in entries {
            switch entry.kind {
            case .int(let range), .intOrDefault(let range): map[entry.option] = range
            default: break
            }
        }
        return map
    }()

    /// CUPS-Optionen, die über `CUPSOptions` keine Wirkung hätten (sie kommen aus `Language` bzw.
    /// dem Etikettenformat).
    static let ineffectivePassthrough: Set<String> = [CUPSOptionName.language, CUPSOptionName.labelWidth,
                                                      CUPSOptionName.labelHeight]

    // MARK: - Lesen

    /// Liest ein Einstellungs-Dictionary. `path` ist sein Ort (`DefaultPrintSettings`,
    /// `Printers[0].Settings`). Ungültige Werte entfallen mit einem Fehler, Werte außerhalb des
    /// Bereichs werden begrenzt und als Warnung gemeldet, unbekannte Schlüssel als Warnung.
    public static func patch(_ dictionary: [String: Any], path: String) -> (ManagedSettingsPatch, [ManagedIssue]) {
        var patch = ManagedSettingsPatch()
        var issues: [ManagedIssue] = []
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        for key in dictionary.keys.sorted() {
            guard let raw = dictionary[key] else { continue }
            let here = path + "." + key
            if key == resumeKey {
                if let value = ManagedValue.bool(raw) {
                    patch.resumeAfterError = value
                } else {
                    issues.append(.error(here, "Erwartet wird ein Wahrheitswert (true/false)."))
                }
                continue
            }
            if key == reprintKey {
                if let value = ManagedValue.int(raw) {
                    let clamped = min(max(value, 0), PrintSettings.maxReprintAfterError)
                    if clamped != value {
                        issues.append(.warning(here, "\(value) liegt außerhalb von 0…\(PrintSettings.maxReprintAfterError) – verwendet wird \(clamped)."))
                    }
                    patch.reprintAfterError = clamped
                } else {
                    issues.append(.error(here, "Erwartet wird eine ganze Zahl von 0 bis \(PrintSettings.maxReprintAfterError)."))
                }
                continue
            }
            if key == passthroughKey {
                guard let options = raw as? [String: Any] else {
                    issues.append(.error(here, "Erwartet wird ein Dictionary mit CUPS-Optionen (lw…)."))
                    continue
                }
                for name in options.keys.sorted() {
                    let optionPath = here + "." + name
                    guard CUPSOptionName.all.contains(name) else {
                        issues.append(.error(optionPath, "Unbekannte CUPS-Option (erlaubt sind nur die lw…-Optionen des Treibers)."))
                        continue
                    }
                    guard let value = options[name].flatMap(ManagedValue.string) else {
                        issues.append(.error(optionPath, "Erwartet wird ein Text."))
                        continue
                    }
                    if ineffectivePassthrough.contains(name) {
                        issues.append(.warning(optionPath, "Ohne Wirkung – Sprache und Etikettengröße kommen aus Language bzw. Stock/LabelSize."))
                        continue
                    }
                    if let range = ranges[name], let number = Int(value.trimmingCharacters(in: .whitespaces)),
                       !range.contains(number) {
                        let clamped = min(max(number, range.lowerBound), range.upperBound)
                        issues.append(.warning(optionPath, "\(number) liegt außerhalb von \(range.lowerBound)…\(range.upperBound) – verwendet wird \(clamped)."))
                    }
                    patch.passthrough[name] = value
                }
                continue
            }
            guard let entry = byKey[key] else {
                let suggestion = keys.first { $0.caseInsensitiveCompare(key) == .orderedSame }
                issues.append(.warning(here, "Unbekannte Einstellung – wird ignoriert"
                                       + (suggestion.map { " (gemeint ist wohl „\($0)“)" } ?? "") + "."))
                continue
            }
            switch value(raw, entry: entry, path: here) {
            case .success(let (value, issue)):
                patch.options[entry.option] = value
                if let issue { issues.append(issue) }
            case .failure(let issue):
                issues.append(issue.issue)
            }
        }
        return (patch, issues)
    }

    /// Wert eines Eintrags als CUPS-Wert (mit Warnung bei Begrenzung).
    private static func value(_ raw: Any, entry: Entry, path: String) -> Result<(String, ManagedIssue?), ManagedIssueBox> {
        func clampedInt(_ number: Int, _ range: ClosedRange<Int>) -> (String, ManagedIssue?) {
            let clamped = min(max(number, range.lowerBound), range.upperBound)
            let issue: ManagedIssue? = clamped == number ? nil
                : .warning(path, "\(number) liegt außerhalb von \(range.lowerBound)…\(range.upperBound) – verwendet wird \(clamped).")
            return (String(clamped), issue)
        }
        switch entry.kind {
        case .intOrDefault(let range):
            if let text = raw as? String,
               text.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(CUPSOptionName.defaultValue) == .orderedSame {
                return .success((CUPSOptionName.defaultValue, nil))
            }
            guard let number = ManagedValue.int(raw) else {
                return .failure(ManagedIssueBox(.error(path, "Erwartet wird eine ganze Zahl (\(range.lowerBound)…\(range.upperBound)) oder „Default“.")))
            }
            return .success(clampedInt(number, range))
        case .int(let range):
            guard let number = ManagedValue.int(raw) else {
                return .failure(ManagedIssueBox(.error(path, "Erwartet wird eine ganze Zahl (\(range.lowerBound)…\(range.upperBound)).")))
            }
            return .success(clampedInt(number, range))
        case .bool:
            guard let flag = ManagedValue.bool(raw) else {
                return .failure(ManagedIssueBox(.error(path, "Erwartet wird ein Wahrheitswert (true/false).")))
            }
            return .success((flag ? "True" : "False", nil))
        case .choice(let map):
            guard let text = ManagedValue.string(raw),
                  let value = map[text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] else {
                let allowed = Array(Set(map.values)).sorted { a, b in
                    // Zahlen numerisch, sonst alphabetisch; „Default“ zuletzt.
                    if a == CUPSOptionName.defaultValue { return false }
                    if b == CUPSOptionName.defaultValue { return true }
                    if let x = Int(a), let y = Int(b) { return x < y }
                    return a < b
                }
                return .failure(ManagedIssueBox(.error(path, "Ungültiger Wert „\(ManagedValue.describe(raw))“ (erlaubt: \(allowed.joined(separator: ", "))).")))
            }
            return .success((value, nil))
        case .commands:
            guard let text = raw as? String else {
                return .failure(ManagedIssueBox(.error(path, "Erwartet wird Text (Rohbefehle, z. B. ZPL).")))
            }
            return .success((text.isEmpty ? "" : CUPSCommandEncoding.encode(text), nil))
        }
    }

    /// Ergebnis-Hülle für ``value(_:entry:path:)`` (`Result` braucht einen `Error`-Typ).
    struct ManagedIssueBox: Error {
        let issue: ManagedIssue
        init(_ issue: ManagedIssue) { self.issue = issue }
    }

    // MARK: - Auflösen

    /// Wirksame Einstellungen eines verwalteten Druckers:
    /// `PrintSettings.default.cupsOptions()` → `DefaultPrintSettings` (Anzeigenamen, dann dessen
    /// `CUPSOptions`) → `Printers[].Settings` (Anzeigenamen, dann dessen `CUPSOptions`) →
    /// `PrintSettings(cupsOptions:)` → `ResumeAfterError`/`ReprintAfterError`.
    ///
    /// - Parameter path: Ort des Drucker-Dictionarys (`Printers[0].Settings`).
    public static func resolve(defaults: [String: Any]?, printer: [String: Any]?, path: String) -> (PrintSettings, [ManagedIssue]) {
        var issues: [ManagedIssue] = []
        var defaultsPatch = ManagedSettingsPatch()
        var printerPatch = ManagedSettingsPatch()
        if let defaults {
            let (patch, found) = self.patch(defaults, path: "DefaultPrintSettings")
            defaultsPatch = patch
            issues += found
        }
        if let printer {
            let (patch, found) = self.patch(printer, path: path)
            printerPatch = patch
            issues += found
        }
        return (resolve(defaults: defaultsPatch, printer: printerPatch), issues)
    }

    /// Wie ``resolve(defaults:printer:path:)`` mit bereits gelesenen Teil-Einstellungen.
    public static func resolve(defaults: ManagedSettingsPatch?, printer: ManagedSettingsPatch?) -> PrintSettings {
        var settings = PrintSettings.default
        if let defaults { settings = defaults.applied(to: settings) }
        if let printer { settings = printer.applied(to: settings) }
        return settings
    }

    // MARK: - Fingerabdruck

    /// SHA-256 (hex) der sortierten `cupsOptions()` samt `resumeAfterError`/`reprintAfterError` –
    /// unabhängig von der Reihenfolge, ändert sich mit jedem Wert.
    public static func fingerprint(_ settings: PrintSettings) -> String {
        var lines = settings.cupsOptions().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        lines.append("resumeAfterError=\(settings.resumeAfterError)")
        lines.append("reprintAfterError=\(min(max(settings.reprintAfterError, 0), PrintSettings.maxReprintAfterError))")
        return SHA256Hasher.hexDigest(Data(lines.joined(separator: "\n").utf8))
    }
}

// MARK: - Werte aus Property-Lists

/// Werte aus Property-Lists bzw. `UserDefaults`: Zahlen und Wahrheitswerte auch als Text, weil
/// Intune-Admins oft Text eintippen (`<string>20</string>`).
enum ManagedValue {
    /// Wahrheitswert der Property-List? (Unter Linux liefert sie `Bool`, ganze Zahlen kommen als
    /// `NSNumber`, das sich ebenfalls in `Bool` umwandeln ließe; auf macOS sind Wahrheitswerte
    /// `CFBoolean`.)
    static func isBoolean(_ value: Any) -> Bool {
        if type(of: value) == Bool.self { return true }
        guard let number = value as? NSNumber else { return false }
        #if canImport(Darwin)
        return CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID()
        #else
        return String(describing: type(of: number)) == "__NSCFBoolean"
        #endif
    }

    static func bool(_ value: Any) -> Bool? {
        if isBoolean(value) { return value as? Bool }
        if let text = value as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "yes", "1", "ja", "on", "wahr": return true
            case "false", "no", "0", "nein", "off", "falsch": return false
            default: return nil
            }
        }
        if let number = int(value) { return number == 0 ? false : (number == 1 ? true : nil) }
        return nil
    }

    static func int(_ value: Any) -> Int? {
        if isBoolean(value) { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let integer = Int(trimmed) { return integer }
            if let double = Double(trimmed.replacingOccurrences(of: ",", with: ".")) { return integral(double) }
            return nil
        }
        if let integer = value as? Int { return integer }
        if let double = value as? Double { return integral(double) }
        if let number = value as? NSNumber { return integral(number.doubleValue) }
        return nil
    }

    static func double(_ value: Any) -> Double? {
        if isBoolean(value) { return nil }
        if let text = value as? String {
            let double = Double(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
            return double.flatMap { $0.isFinite ? $0 : nil }
        }
        if let double = value as? Double { return double.isFinite ? double : nil }
        if let integer = value as? Int { return Double(integer) }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number.doubleValue : nil }
        return nil
    }

    /// Text; Zahlen werden als Text angenommen (z. B. eine rein numerische `ID`).
    static func string(_ value: Any) -> String? {
        if let text = value as? String { return text }
        if isBoolean(value) { return nil }
        if let integer = value as? Int { return String(integer) }
        if let number = value as? NSNumber {
            if let integer = integral(number.doubleValue) { return String(integer) }
            return number.stringValue
        }
        if let double = value as? Double { return integral(double).map(String.init) ?? String(double) }
        return nil
    }

    private static func integral(_ double: Double) -> Int? {
        guard double.isFinite, double.rounded() == double, abs(double) < 1e15 else { return nil }
        return Int(double)
    }

    /// Kurze Darstellung für Meldungen.
    static func describe(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let flag = value as? Bool { return flag ? "true" : "false" }
        return String(describing: value)
    }
}
