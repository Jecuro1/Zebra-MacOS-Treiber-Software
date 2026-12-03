import Foundation
import LabelWerkCore

/// Soll-Zustand einer CUPS-Warteschlange eines verwalteten Druckers bzw. Etikettentyps
/// (`lwctl managed apply`).
public struct ManagedQueueTarget: Equatable, Sendable {
    /// Besitzer: Drucker-`ID` und (bei Etikettentypen) Typ-`ID`.
    public struct Owner: Equatable, Hashable, Sendable {
        public var printerID: String
        public var labelTypeID: String?

        public init(printerID: String, labelTypeID: String? = nil) {
            self.printerID = printerID
            self.labelTypeID = labelTypeID
        }
    }

    /// Gewünschter Name (`LabelWerk_<ID>`, `<Druckerwarteschlange>_<Typ-ID>` bzw. `QueueName`).
    public var queueName: String
    /// Beschreibung im Druckdialog (`-D`).
    public var description: String
    public var location: String?
    public var deviceHost: String
    public var port: Int
    /// Katalogmodell (`nil` = generische PPD).
    public var modelID: String?
    public var resolution: Resolution
    public var language: PrinterLanguage
    /// Etikettengröße (Standard-Seitengröße der Warteschlange).
    public var labelSize: QueueLabelSize?
    /// Etikettenformat dazu (für die Prüfung „passt auf den Drucker“; `nil` = unbekannt).
    public var stock: LabelStock?
    /// Einstellungen der Warteschlange samt `lwLabelWidth`/`lwLabelHeight` (``PrintSettings/withLabelSize(of:)``).
    public var settings: PrintSettings
    /// ``ManagedPrintSettings/fingerprint(_:)`` von ``settings``.
    public var fingerprint: String
    /// Fingerabdruck von Beschreibung, Standort, Gerät, Modell, Auflösung und Sprache.
    public var identityFingerprint: String
    /// Gesperrt (`Locked`): Abweichungen werden bei jedem Lauf zurückgesetzt.
    public var enforce: Bool
    public var isDefault: Bool
    public var owner: Owner

    public init(queueName: String, description: String, location: String?, deviceHost: String, port: Int,
                modelID: String?, resolution: Resolution, language: PrinterLanguage, labelSize: QueueLabelSize?,
                stock: LabelStock?, settings: PrintSettings, enforce: Bool, isDefault: Bool, owner: Owner) {
        self.queueName = queueName
        self.description = description
        self.location = location
        self.deviceHost = deviceHost
        self.port = port
        self.modelID = modelID
        self.resolution = resolution
        self.language = language
        self.labelSize = labelSize
        self.stock = stock
        self.settings = settings
        self.fingerprint = ManagedPrintSettings.fingerprint(settings)
        self.identityFingerprint = Self.identityFingerprint(description: description, location: location, host: deviceHost,
                                                            port: port, modelID: modelID, resolution: resolution,
                                                            language: language)
        self.enforce = enforce
        self.isDefault = isDefault
        self.owner = owner
    }

    static func identityFingerprint(description: String, location: String?, host: String, port: Int, modelID: String?,
                                    resolution: Resolution, language: PrinterLanguage) -> String {
        let lines = ["description=\(description)", "location=\(location ?? "")",
                     "device=\(QueueAdoption.normalizedHost(host) ?? host):\(port)", "model=\(modelID ?? "generic")",
                     "dpi=\(resolution.dpi)", "language=\(language.rawValue)"]
        return SHA256Hasher.hexDigest(Data(lines.joined(separator: "\n").utf8))
    }

    /// Katalogmodell.
    public var model: PrinterModel? { modelID.flatMap { ModelCatalog.shared.model(id: $0) } }

    /// `lpadmin`-Plan der Einstellungen (wie die App, ``QueueDefaults/plan(settings:language:removingStale:resolution:labelSize:maxSpeed:)``).
    public func defaultsPlan(removingStale: Bool) -> QueueDefaults.Plan {
        QueueDefaults.plan(settings: settings, language: language, removingStale: removingStale, resolution: resolution,
                           labelSize: labelSize, maxSpeed: model?.maxSpeed(resolution))
    }

    /// Druckt eine Warteschlange mit `deviceURI` auf dieses Gerät (`socket://`/`labelwerk://`, gleicher
    /// Host und Port)?
    public func isSameDevice(_ deviceURI: String) -> Bool {
        guard let endpoint = QueueAdoption.deviceEndpoint(ofDeviceURI: deviceURI),
              QueueAdoption.rawSchemes.contains(endpoint.scheme),
              let host = QueueAdoption.normalizedHost(deviceHost)
        else { return false }
        return endpoint.host == host && (endpoint.port ?? QueueAdoption.rawPort) == port
    }
}

/// Eine vorhandene CUPS-Warteschlange (`lpstat -v`, `lpstat -d`, `lpoptions -p`).
public struct QueueSnapshot: Equatable, Sendable {
    public var name: String
    public var deviceURI: String
    /// Verwendet den LabelWerk-Treiber.
    public var isLabelWerk: Bool
    /// Standarddrucker des Systems (Erweiterung des Entwurfs).
    public var isDefault: Bool
    /// Werte laut `lpoptions -p <name>`.
    public var options: [String: String]

    public init(name: String, deviceURI: String, isLabelWerk: Bool, isDefault: Bool = false, options: [String: String] = [:]) {
        self.name = name
        self.deviceURI = deviceURI
        self.isLabelWerk = isLabelWerk
        self.isDefault = isDefault
        self.options = options
    }
}

/// Schritt von `lwctl managed apply`.
public enum QueueOperation: Equatable, Sendable {
    /// Neue Warteschlange mit ``ManagedQueueTarget/queueName``.
    case create(ManagedQueueTarget)
    /// Eine vorhandene LabelWerk-Warteschlange für dasselbe Gerät (und dieselbe Größe) wird übernommen
    /// und als Zuordnung gemerkt (nie entfernt). `applySettings`: Einstellungen der Verwaltung setzen.
    case reuse(existingName: String, ManagedQueueTarget, applySettings: Bool)
    /// Vorhandene Warteschlange aktualisieren: mit `applySettings` alle Einstellungen der Verwaltung
    /// (neuer Fingerabdruck, Abweichung bei gesperrten Druckern, Gerät geändert), sonst nur
    /// Beschreibung, Standort, Modell/PPD – die Einstellungen der Warteschlange bleiben.
    case updateDefaults(name: String, ManagedQueueTarget, applySettings: Bool)
    /// Alles passt.
    case keep(name: String, ManagedQueueTarget)
    /// Nicht mehr vorgesehene, von der Verwaltung angelegte Warteschlange entfernen.
    case remove(name: String)
    /// Standarddrucker setzen (`lpadmin -d`).
    case setDefault(name: String)

    /// Name der betroffenen Warteschlange.
    public var queueName: String {
        switch self {
        case .create(let target): return target.queueName
        case .reuse(let name, _, _), .updateDefaults(let name, _, _), .keep(let name, _): return name
        case .remove(let name), .setDefault(let name): return name
        }
    }

    /// Soll-Zustand (nicht bei `remove`/`setDefault`).
    public var target: ManagedQueueTarget? {
        switch self {
        case .create(let target): return target
        case .reuse(_, let target, _), .updateDefaults(_, let target, _), .keep(_, let target): return target
        case .remove, .setDefault: return nil
        }
    }

    /// Kurzname für Ausgabe und JSON: `create`, `reuse`, `update`, `keep`, `remove`, `setDefault`.
    public var action: String {
        switch self {
        case .create: return "create"
        case .reuse: return "reuse"
        case .updateDefaults: return "update"
        case .keep: return "keep"
        case .remove: return "remove"
        case .setDefault: return "setDefault"
        }
    }
}

/// Plant die CUPS-Warteschlangen verwalteter Drucker (Gerätebereich, `lwctl managed apply`).
public enum ManagedQueuePlanner {

    /// Warteschlangen der Konfiguration: je Drucker eine, dazu eine je Etikettentyp (Einstellungen
    /// ``LabelType/settings(printerSettings:printerStock:stock:)``).
    public static func targets(for config: ManagedConfiguration) -> [ManagedQueueTarget] {
        var result: [ManagedQueueTarget] = []
        for printer in config.printers ?? [] {
            let stock = printer.stock.labelStock()
            let model = printer.model
            let owner = ManagedQueueTarget.Owner(printerID: printer.id)
            result.append(ManagedQueueTarget(
                queueName: printer.queueName, description: printer.name, location: printer.location,
                deviceHost: printer.host, port: printer.port, modelID: printer.modelID, resolution: printer.resolution,
                language: printer.language, labelSize: stock.map(QueueLabelSize.init(stock:)), stock: stock,
                settings: printer.settings.withLabelSize(of: stock), enforce: printer.isLocked, isDefault: printer.isDefault,
                owner: owner))
            for type in printer.labelTypes {
                let typeStock = type.stock.labelStock()
                let labelType = LabelType(id: ManagedIdentity.labelTypeUUID(printerManagedID: printer.id, typeID: type.id),
                                          name: type.name, stockID: type.stock.stockID, overrides: type.overrides)
                let settings = labelType.settings(printerSettings: printer.settings, printerStock: stock, stock: typeStock)
                let description = LabelTypeQueueNaming.description(printerName: printer.name, modelName: model?.displayName,
                                                                   host: printer.host, typeName: type.name)
                result.append(ManagedQueueTarget(
                    queueName: ManagedIdentity.labelTypeQueueName(printerQueue: printer.queueName, type: type),
                    description: description, location: printer.location, deviceHost: printer.host, port: printer.port,
                    modelID: printer.modelID, resolution: printer.resolution, language: printer.language,
                    labelSize: typeStock.map(QueueLabelSize.init(stock:)), stock: typeStock, settings: settings,
                    enforce: printer.isLocked, isDefault: false,
                    owner: ManagedQueueTarget.Owner(printerID: printer.id, labelTypeID: type.id)))
            }
        }
        return result
    }

    /// Plant die Schritte.
    ///
    /// * Name: die gemerkte Zuordnung einer übernommenen Warteschlange (`createdByManaged == false`),
    ///   solange sie noch auf das Gerät druckt, sonst ``ManagedQueueTarget/queueName``.
    /// * Gibt es die Warteschlange: ``QueueOperation/keep(name:_:)``, wenn Fingerabdrücke und Stand
    ///   passen; ``QueueOperation/updateDefaults(name:_:applySettings:)`` mit Einstellungen bei neuem
    ///   Fingerabdruck, fehlgeschlagenem letzten Lauf, anderem Gerät oder (nur gesperrt) einer
    ///   Abweichung der von `lpoptions` gemeldeten Werte; ohne Einstellungen bei geänderter Beschreibung,
    ///   Standort, Modell, Auflösung oder Sprache. Eine vorhandene, nicht gemerkte LabelWerk-Warteschlange
    ///   des Geräts mit dem Zielnamen wird übernommen (``QueueOperation/reuse(existingName:_:applySettings:)``).
    /// * Sonst: Übernahme einer vorhandenen LabelWerk-Warteschlange für dasselbe Gerät und dieselbe
    ///   Etikettengröße (Druckerwarteschlange: auch ohne gemeldete Größe), sonst ``QueueOperation/create(_:)``.
    /// * Standarddrucker: ``QueueOperation/setDefault(name:)``, wenn er es noch nicht ist.
    /// * `prune`: ``QueueOperation/remove(name:)`` für Warteschlangen, die `applied.json` als von der
    ///   Verwaltung angelegt führt, die kein Ziel mehr verwendet und die noch als LabelWerk-Warteschlange
    ///   vorhanden sind. Übernommene Warteschlangen werden nie entfernt.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    public static func reconcile(targets: [ManagedQueueTarget], applied: ManagedAppliedRecord?,
                                 existingQueues: [QueueSnapshot], prune: Bool = true) -> [QueueOperation] {
        func snapshot(_ name: String) -> QueueSnapshot? {
            existingQueues.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        var operations: [QueueOperation] = []
        var used = Set<String>()
        let wantedNames = Set(targets.map { $0.queueName.lowercased() })
        let recordedNames = Set((applied?.queues ?? []).map { $0.queueName.lowercased() })

        for target in targets {
            let record = applied?.entry(printerID: target.owner.printerID, labelTypeID: target.owner.labelTypeID)
            var name = target.queueName
            if let record, !record.createdByManaged, let mapped = snapshot(record.queueName), mapped.isLabelWerk,
               target.isSameDevice(mapped.deviceURI), !used.contains(mapped.name.lowercased()) {
                name = mapped.name
            }
            let operation: QueueOperation
            var currentlyDefault = false
            if let existing = snapshot(name) {
                name = existing.name
                currentlyDefault = existing.isDefault
                let recordMatches = record.map { $0.queueName.caseInsensitiveCompare(name) == .orderedSame } ?? false
                if !existing.isLabelWerk || !target.isSameDevice(existing.deviceURI) {
                    // Fremde Warteschlange gleichen Namens bzw. eigene, die auf ein anderes Gerät zeigt: Die
                    // Ausführung ersetzt sie nur, wenn `applied.json` sie als von der Verwaltung angelegt führt.
                    operation = recordMatches && record?.createdByManaged == true && existing.isLabelWerk
                        ? .updateDefaults(name: name, target, applySettings: true)
                        : .create(target)
                } else if !recordMatches {
                    operation = .reuse(existingName: name, target, applySettings: true)
                } else if let record {
                    let settingsChanged = record.status != .ok || record.fingerprint != target.fingerprint
                    let drift = target.enforce && hasDrift(existing, target: target)
                    if settingsChanged || drift {
                        operation = .updateDefaults(name: name, target, applySettings: true)
                    } else if record.identity != target.identityFingerprint {
                        operation = .updateDefaults(name: name, target, applySettings: false)
                    } else {
                        operation = .keep(name: name, target)
                    }
                } else {
                    operation = .keep(name: name, target)
                }
            } else if let candidate = reusableQueue(for: target, in: existingQueues, used: used, wantedNames: wantedNames,
                                                   recordedNames: recordedNames) {
                name = candidate.name
                currentlyDefault = candidate.isDefault
                operation = .reuse(existingName: candidate.name, target, applySettings: true)
            } else {
                operation = .create(target)
            }
            used.insert(name.lowercased())
            operations.append(operation)
            if target.isDefault {
                let freshlyCreated: Bool
                if case .create = operation { freshlyCreated = true } else { freshlyCreated = false }
                if freshlyCreated || !currentlyDefault { operations.append(.setDefault(name: name)) }
            }
        }

        if prune, let applied {
            var removed = Set<String>()
            for entry in applied.queues where entry.createdByManaged {
                let key = entry.queueName.lowercased()
                guard !used.contains(key), !removed.contains(key),
                      let existing = snapshot(entry.queueName), existing.isLabelWerk else { continue }
                removed.insert(key)
                operations.append(.remove(name: existing.name))
            }
        }
        return operations
    }

    /// Weicht der von `lpoptions -p` gemeldete Stand vom Soll ab? Verglichen werden nur gemeldete Werte
    /// (Wahrheitswerte ohne Groß-/Kleinschreibung), dazu `lwResumeOnError`/`lwReprintAfterError`.
    public static func hasDrift(_ queue: QueueSnapshot, target: ManagedQueueTarget) -> Bool {
        let plan = target.defaultsPlan(removingStale: false)
        for (name, value) in plan.expected where name != QueueDefaults.pageSizeOption {
            if let actual = queue.options[name], actual.caseInsensitiveCompare(value) != .orderedSame { return true }
        }
        for name in plan.cleared {
            if let actual = queue.options[name], !actual.isEmpty,
               !["none", "false", CUPSOptionName.defaultValue.lowercased()].contains(actual.lowercased()) {
                return true
            }
        }
        let resumeDisabled = QueueDeviceURI.isResumeDisabled(optionValue: queue.options[QueueDeviceURI.resumeOption])
        if resumeDisabled == target.settings.resumeAfterError { return true }
        let reprint = QueueDeviceURI.reprintCount(optionValue: queue.options[QueueDeviceURI.reprintOption])
        if reprint != min(max(target.settings.reprintAfterError, 0), PrintSettings.maxReprintAfterError) { return true }
        return false
    }

    /// Vorhandene LabelWerk-Warteschlange, die das Ziel übernehmen kann: gleiches Gerät, noch nicht
    /// vergeben, weder Zielname eines anderen Ziels noch in `applied.json` geführt; gleiche
    /// Etikettengröße (laut `lwLabelWidth`/`lwLabelHeight`), bei einer Druckerwarteschlange zur Not auch
    /// ohne gemeldete Größe.
    static func reusableQueue(for target: ManagedQueueTarget, in queues: [QueueSnapshot], used: Set<String>,
                              wantedNames: Set<String>, recordedNames: Set<String>) -> QueueSnapshot? {
        let candidates = queues.filter { queue in
            let key = queue.name.lowercased()
            return queue.isLabelWerk && target.isSameDevice(queue.deviceURI) && !used.contains(key)
                && !wantedNames.contains(key) && !recordedNames.contains(key)
        }
        let width = target.settings.labelWidthHundredthsMM
        let height = target.settings.labelHeightHundredthsMM
        func size(_ queue: QueueSnapshot, _ option: String) -> Int? {
            queue.options[option].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        if width > 0, let exact = candidates.first(where: { queue in
            guard let w = size(queue, QueueDefaults.labelWidthOption) else { return false }
            let h = size(queue, QueueDefaults.labelHeightOption) ?? 0
            return abs(w - width) <= 5 && abs(h - height) <= 5
        }) {
            return exact
        }
        guard target.owner.labelTypeID == nil else { return nil }
        return candidates.first { size($0, QueueDefaults.labelWidthOption) == nil }
    }
}
