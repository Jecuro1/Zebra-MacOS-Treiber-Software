import Foundation
import LabelWerkKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `lwctl managed …`: die von der IT verteilte Konfiguration (Intune, Domäne `com.labelwerk.app`)
/// anzeigen, prüfen und als CUPS-Warteschlangen anwenden – im Gerätebereich als root, aus dem
/// Intune-Shell-Skript und dem LaunchDaemon `com.labelwerk.app.managed`
/// (docs/design/intune-universal-print-signing.md §A5).
enum ManagedCommands {

    /// Rückgabewerte von `apply` (steuern die Wiederholungen von Intune).
    enum ApplyExit: Int32 {
        case ok = 0
        /// Mindestens eine Warteschlange ist fehlgeschlagen (die übrigen sind angewendet).
        case queueFailed = 1
        /// Ungültige Konfiguration bzw. falscher Aufruf.
        case invalid = 2
        /// Noch keine verwaltete Konfiguration auf diesem Mac.
        case noConfiguration = 6
        /// LabelWerk-Treiber nicht installiert (PPD-Ordner fehlt).
        case driverMissing = 7
    }

    static let subcommands = ["show", "validate", "apply", "install-watcher", "remove-watcher"]

    /// Erlaubte Optionen je Unterbefehl (alle Optionen stehen in einem `CommandSpec`).
    static let allowedOptions: [String: Set<String>] = [
        "show": ["file"],
        "validate": ["file"],
        "apply": ["file", "dry-run", "no-prune", "ppd-dir", "log", "quiet", "state-dir"],
        "install-watcher": ["interval", "dry-run"],
        "remove-watcher": ["dry-run"],
    ]

    /// Helfer im App-Bundle (Ziel von `/usr/local/bin/lwctl`).
    static let bundledLwctlPath = "/Applications/LabelWerk.app/Contents/Helpers/lwctl"
    static let watcherLabel = "com.labelwerk.app.managed"
    static let watcherPlistPath = "/Library/LaunchDaemons/com.labelwerk.app.managed.plist"
    static let defaultLogPath = "/Library/Logs/LabelWerk/managed-apply.log"
    static let defaultWatcherInterval = 21_600
    static let watcherIntervalRange = 300...604_800
    static let launchctlFallbacks = ["/bin/launchctl"]

    static func run(_ context: Context) async throws -> ExitCode {
        let subcommand = context.arguments.arguments[0].trimmingCharacters(in: .whitespaces).lowercased()
        guard let allowed = allowedOptions[subcommand] else {
            throw CLIError.usage("Unbekannter Unterbefehl „\(context.arguments.arguments[0])“ für „lwctl managed“ "
                                 + "(erlaubt: \(subcommands.joined(separator: ", "))). Hilfe: lwctl help managed")
        }
        let given = Set(context.arguments.values.keys).union(context.arguments.flags)
        let global = Set(CommandCatalog.globalOptions.map(\.long))
        if let extra = given.subtracting(allowed).subtracting(global).sorted().first {
            throw CLIError.usage("Die Option „--\(extra)“ gilt nicht für „lwctl managed \(subcommand)“. Hilfe: lwctl help managed")
        }
        switch subcommand {
        case "show": return try show(context, requireFile: false)
        case "validate": return try show(context, requireFile: true)
        case "apply": return try await apply(context)
        case "install-watcher": return try await installWatcher(context)
        default: return try await removeWatcher(context)
        }
    }

    /// Beendet mit einem Rückgabewert (6 und 7 kennt ``ExitCode`` nicht: dann direkt `exit`).
    static func finish(_ code: ApplyExit) -> ExitCode {
        switch code {
        case .ok: return .success
        case .queueFailed: return .failure
        case .invalid: return .usage
        case .noConfiguration, .driverMissing: exit(code.rawValue)
        }
    }

    // MARK: - Konfiguration laden

    struct Loaded {
        var result: ManagedParseResult
        var path: String
        /// Gerätedatei (sonst `--file`).
        var isDevice: Bool
    }

    /// Gerätedatei: `/Library/Managed Preferences/com.labelwerk.app.plist` (für Tests überschreibbar mit
    /// `LWCTL_MANAGED_PLIST`; die Prüfung „gehört root“ gilt auch dann).
    static var devicePlistPath: String {
        let override = ProcessInfo.processInfo.environment["LWCTL_MANAGED_PLIST"] ?? ""
        return override.isEmpty ? ManagedConfiguration.devicePlistPath : override
    }

    /// Liest `--file` bzw. die Gerätedatei; `nil`, wenn es keine Gerätedatei gibt.
    static func load(_ context: Context, requireFile: Bool) throws -> Loaded? {
        if let file = context.arguments.value("file") {
            let path = (file as NSString).expandingTildeInPath
            do {
                let result = try ManagedConfigurationParser.parse(fileAt: URL(fileURLWithPath: path), requireRootOwned: false)
                return Loaded(result: result, path: path, isDevice: false)
            } catch let error as ManagedConfigurationParser.FileError {
                switch error {
                case .notFound: throw CLIError.usage("Die Datei „\(path)“ gibt es nicht.")
                default: throw CLIError.usage(error.errorDescription ?? "„\(path)“ ist nicht lesbar.")
                }
            }
        }
        if requireFile {
            throw CLIError.usage("Bitte die zu prüfende Datei angeben: lwctl managed validate --file com.labelwerk.app.plist")
        }
        let path = devicePlistPath
        do {
            let result = try ManagedConfigurationParser.parse(fileAt: URL(fileURLWithPath: path), requireRootOwned: true)
            return Loaded(result: result, path: path, isDevice: true)
        } catch let error as ManagedConfigurationParser.FileError {
            if case .notFound = error { return nil }
            throw CLIError.usage(error.errorDescription ?? "„\(path)“ ist nicht lesbar.")
        }
    }

    // MARK: - show / validate

    /// Eine geplante Warteschlange in der Ausgabe von `show --json`.
    struct QueueSummary: Encodable {
        var queueName: String
        var description: String
        var printerID: String
        var labelTypeID: String?
        var deviceURI: String
        var labelSize: String?
        var locked: Bool
        var isDefault: Bool
    }

    struct ShowResult: Encodable {
        var source: String
        var device: Bool
        var configuration: ManagedConfiguration
        var issues: [ManagedIssue]
        var hasErrors: Bool
        var queues: [QueueSummary]
    }

    static func queueSummaries(_ config: ManagedConfiguration) -> [QueueSummary] {
        ManagedQueuePlanner.targets(for: config).map { target in
            QueueSummary(queueName: target.queueName, description: target.description, printerID: target.owner.printerID,
                         labelTypeID: target.owner.labelTypeID,
                         deviceURI: QueueDeviceURI.networkURI(host: target.deviceHost, port: target.port,
                                                              resume: target.settings.resumeAfterError),
                         labelSize: target.labelSize.map(sizeText), locked: target.enforce, isDefault: target.isDefault)
        }
    }

    static func sizeText(_ size: QueueLabelSize) -> String {
        LabelSizing.format(size.widthMM, decimalSeparator: ".") + "x" + LabelSizing.format(size.heightMM, decimalSeparator: ".") + "mm"
    }

    static func show(_ context: Context, requireFile: Bool) throws -> ExitCode {
        guard let loaded = try load(context, requireFile: requireFile) else {
            if context.json {
                try Console.json(["source": devicePlistPath, "configured": "false"])
            } else {
                Console.out("Keine verwaltete Konfiguration auf diesem Mac (\(devicePlistPath) fehlt).")
            }
            return finish(.noConfiguration)
        }
        let config = loaded.result.configuration
        let issues = loaded.result.issues
        if context.json {
            try Console.json(ShowResult(source: loaded.path, device: loaded.isDevice, configuration: config, issues: issues,
                                        hasErrors: loaded.result.hasErrors, queues: queueSummaries(config)))
            return loaded.result.hasErrors ? finish(.invalid) : .success
        }
        printConfiguration(config, source: loaded.path, isDevice: loaded.isDevice)
        Console.out()
        printIssues(issues)
        if requireFile {
            Console.out(loaded.result.hasErrors
                        ? "\nDie Konfiguration enthält Fehler – betroffene Einträge werden nicht angewendet."
                        : "\nDie Konfiguration ist gültig.")
        }
        return loaded.result.hasErrors ? finish(.invalid) : .success
    }

    static func yesNo(_ value: Bool?, yes: String = "ja", no: String = "nein") -> String? {
        value.map { $0 ? yes : no }
    }

    static func printConfiguration(_ config: ManagedConfiguration, source: String, isDevice: Bool) {
        Console.field("Quelle", source + (isDevice ? " (Geräteprofil)" : ""))
        Console.field("Version", String(config.schemaVersion))
        Console.field("Revision", config.revision)
        Console.field("Updates", yesNo(config.updatesEnabled, yes: "erlaubt", no: "von der IT verteilt (aus)"))
        Console.field("Eigene Drucker", yesNo(config.allowUserPrinters, yes: "erlaubt", no: "nicht erlaubt"))
        Console.field("Eigene Netze", yesNo(config.allowUserDiscoveryNetworks, yes: "erlaubt", no: "nicht erlaubt"))
        Console.field("Netze", config.discoveryNetworks?.joined(separator: ", "))
        Console.field("Ausgeblendet", config.hiddenFeatures.isEmpty ? nil : config.hiddenFeatures.sorted().map(\.rawValue).joined(separator: ", "))
        Console.field("Sperre", yesNo(config.lockPrinterSettings, yes: "Druckereinstellungen gesperrt", no: "nur Startwerte"))
        Console.field("Assistent", yesNo(config.skipOnboarding, yes: "übersprungen", no: "angezeigt"))
        Console.field("Anmeldung", yesNo(config.launchAtLogin, yes: "beim Anmelden starten", no: "nicht starten"))
        if !config.appPreferences.isEmpty {
            Console.field("App", "festgelegt: " + config.appPreferences.forcedKeys.joined(separator: ", "))
        }
        if let up = config.universalPrint {
            var parts = [up.effectiveEnabled ? "aktiv" : "aus"]
            if let tenant = up.tenantID { parts.append("Mandant \(tenant)") }
            if let client = up.clientID { parts.append("App \(client)") }
            Console.field("Universal Print", parts.joined(separator: ", "))
        }
        if config.keepsPreviousPrinters {
            Console.field("Drucker", "unverändert (Liste nicht auswertbar, siehe Meldungen)")
            return
        }
        let printers = config.printers ?? []
        Console.field("Drucker", printers.isEmpty ? (config.printers == nil ? "keine verwaltet" : "keine (Liste leer)") : String(printers.count))
        let targets = ManagedQueuePlanner.targets(for: config)
        for printer in printers {
            var traits = [printer.model?.displayName ?? "generisch", "\(printer.resolution.dpi) dpi", printer.language.displayName]
            if printer.isLocked { traits.append("gesperrt") }
            if printer.isDefault { traits.append("Standarddrucker") }
            if printer.publishToUniversalPrint { traits.append("Universal Print") }
            Console.out("  \(printer.id): \(printer.name) – \(ConnectionDescriptor.tcp(host: printer.host, port: printer.port).uriString)")
            Console.out("    " + traits.joined(separator: ", "))
            for target in targets where target.owner.printerID == printer.id {
                let size = target.labelSize.map { $0.germanName } ?? "Etikett unbekannt"
                let kind = target.owner.labelTypeID.map { "Etikettentyp \($0)" } ?? "Warteschlange"
                Console.out("    \(kind): \(target.queueName) („\(target.description)“, \(size))")
            }
        }
    }

    static func printIssues(_ issues: [ManagedIssue]) {
        guard !issues.isEmpty else {
            Console.out("Keine Meldungen.")
            return
        }
        let errors = issues.filter { $0.severity == .error }.count
        let warnings = issues.filter { $0.severity == .warning }.count
        Console.out("Meldungen: \(errors) Fehler, \(warnings) Warnung\(warnings == 1 ? "" : "en"), "
                    + "\(issues.count - errors - warnings) Hinweis\(issues.count - errors - warnings == 1 ? "" : "e")")
        for issue in issues.sorted(by: { ($1.severity, $0.path) < ($0.severity, $1.path) }) {
            Console.out("  " + issue.text)
        }
    }

    // MARK: - apply

    /// Ergebnis eines Schritts (JSON von `apply --json`).
    struct OperationResult: Encodable {
        var action: String
        var queue: String
        var printerID: String?
        var labelTypeID: String?
        /// Werden die Einstellungen der Verwaltung gesetzt?
        var applySettings: Bool?
        var commands: [[String]] = []
        /// `planned` (Probelauf), `ok`, `failed`, `unchanged`.
        var status: String
        var message: String?
        var warnings: [String] = []
    }

    struct ApplySummary: Encodable {
        var source: String?
        var device: Bool
        var revision: String
        var dryRun: Bool
        var exitCode: Int32
        var issues: [ManagedIssue]
        var operations: [OperationResult]
        /// Geschriebenes `applied.json` (`nil` im Probelauf).
        var appliedRecord: String?
        var message: String?
    }

    /// Protokolldatei (`--log`): Zeilen mit Zeitstempel, am Ende angehängt.
    struct ApplyLog {
        var path: String?
        var lines: [String] = []

        mutating func add(_ text: String) { lines.append(text) }

        func flush() {
            guard let path, !lines.isEmpty else { return }
            let url = URL(fileURLWithPath: path)
            let stamp = ISO8601DateFormatter().string(from: Date())
            let text = lines.map { "\(stamp) \($0)" }.joined(separator: "\n") + "\n"
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o755])
                if !FileManager.default.fileExists(atPath: path) {
                    FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644])
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(text.utf8))
            } catch {
                Console.err("lwctl: Das Protokoll „\(path)“ konnte nicht geschrieben werden: \(error.localizedDescription)")
            }
        }
    }

    static var isRoot: Bool { getuid() == 0 }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    static func apply(_ context: Context) async throws -> ExitCode {
        let arguments = context.arguments
        let dryRun = arguments.has("dry-run")
        let json = context.json
        let quiet = arguments.has("quiet") || json
        let prune = !arguments.has("no-prune")
        let stateDirectory = arguments.value("state-dir") ?? ManagedAppliedRecord.defaultDirectory
        let recordURL = URL(fileURLWithPath: stateDirectory, isDirectory: true).appendingPathComponent(ManagedAppliedRecord.fileName)
        var log = ApplyLog(path: arguments.value("log"))
        func say(_ text: String) {
            log.add(text)
            if !quiet { Console.out(text) }
        }
        func complete(_ code: ApplyExit, summary: ApplySummary) throws -> ExitCode {
            log.add("Ende: Rückgabewert \(code.rawValue)")
            log.flush()
            if json {
                var final = summary
                final.exitCode = code.rawValue
                try Console.json(final)
            }
            return finish(code)
        }
        var summary = ApplySummary(source: nil, device: false, revision: "", dryRun: dryRun, exitCode: 0, issues: [],
                                   operations: [], appliedRecord: nil)

        if !dryRun, !isRoot, ProcessInfo.processInfo.environment["LWCTL_MANAGED_ALLOW_NON_ROOT"] != "1" {
            throw CLIError.usage("„lwctl managed apply“ richtet Warteschlangen für alle Benutzer ein und muss als root laufen "
                                 + "(sudo lwctl managed apply bzw. Intune-Skript „Als angemeldeter Benutzer ausführen: Nein“). "
                                 + "Ohne Änderungen: --dry-run.")
        }

        // 1. Konfiguration und letzter Lauf
        log.add("lwctl managed apply\(dryRun ? " --dry-run" : "") (lwctl \(LabelWerkKitInfo.version))")
        let loaded: Loaded?
        do {
            loaded = try load(context, requireFile: false)
        } catch let error as CLIError {
            log.add("Fehler: \(error.errorDescription ?? "")")
            log.flush()
            throw error
        }
        var applied: ManagedAppliedRecord?
        do {
            applied = try ManagedAppliedRecord.load(from: recordURL)
        } catch {
            let text = "„\(recordURL.path)“ ist nicht lesbar (\(error.localizedDescription)) – sie wird neu geschrieben; "
                + "früher angelegte Warteschlangen werden diesmal nicht entfernt."
            log.add("Hinweis: \(text)")
            if !json { Console.err("Hinweis: \(text)") }
        }
        var config: ManagedConfiguration
        if let loaded {
            config = loaded.result.configuration
            summary.source = loaded.path
            summary.device = loaded.isDevice
            summary.revision = config.revision
            summary.issues = loaded.result.issues
            if !quiet {
                Console.field("Konfiguration", loaded.path)
                Console.field("Revision", config.revision)
            }
            for issue in loaded.result.issues where issue.severity != .info {
                log.add(issue.text)
                if !json { Console.err(issue.text) }
            }
            if loaded.result.hasPrinterErrors {
                let text = "Die Konfiguration enthält Fehler in der Druckerliste – es wird nichts geändert "
                    + "(Prüfen: lwctl managed validate --file …)."
                log.add(text)
                if !json { Console.err("lwctl: \(text)") }
                summary.message = text
                return try complete(.invalid, summary: summary)
            }
            if config.keepsPreviousPrinters {
                let text = "Die verwalteten Drucker bleiben unverändert (siehe Meldungen)."
                say(text)
                summary.message = text
                return try complete(.ok, summary: summary)
            }
        } else if prune, let applied, applied.queues.contains(where: \.createdByManaged) {
            // Profil entfernt: Die von der Verwaltung angelegten Warteschlangen werden entfernt.
            config = ManagedConfiguration()
            let text = "Keine verwaltete Konfiguration mehr (\(devicePlistPath) fehlt) – die von der Verwaltung "
                + "angelegten Warteschlangen werden entfernt."
            say(text)
            summary.message = text
        } else {
            let text = "Noch keine verwaltete Konfiguration auf diesem Mac (\(devicePlistPath) fehlt). "
                + "Sie wird angewendet, sobald das Intune-Profil eintrifft."
            log.add(text)
            if !json { Console.err("lwctl: \(text)") }
            summary.message = text
            return try complete(.noConfiguration, summary: summary)
        }

        let targets = ManagedQueuePlanner.targets(for: config)
        let ppdDirectory = arguments.value("ppd-dir") ?? InstallCommands.defaultPPDDirectory
        var isDirectory: ObjCBool = false
        if !targets.isEmpty,
           !(FileManager.default.fileExists(atPath: ppdDirectory, isDirectory: &isDirectory) && isDirectory.boolValue) {
            let text = "Der LabelWerk-Treiber ist nicht installiert (PPD-Ordner „\(ppdDirectory)“ fehlt). "
                + "Die Warteschlangen werden angelegt, sobald das LabelWerk-Paket installiert ist."
            log.add(text)
            if !json { Console.err("lwctl: \(text)") }
            summary.message = text
            return try complete(.driverMissing, summary: summary)
        }

        // 2. Vorhandene Warteschlangen, 3. Plan
        let queues = await CUPSQueues.list()
        let snapshots = queues.map { queue in
            QueueSnapshot(name: queue.name, deviceURI: queue.deviceURI, isLabelWerk: InstallCommands.isLabelWerkQueue(queue),
                          isDefault: queue.info.isDefault, options: queue.options)
        }
        let operations = ManagedQueuePlanner.reconcile(targets: targets, applied: applied, existingQueues: snapshots, prune: prune)
        if !quiet { Console.out() }

        // 4. Ausführen
        let lpadmin = ToolRunner.locate("lpadmin", fallbacks: InstallCommands.lpadminFallbacks)
        var records: [ManagedAppliedRecord.Queue] = []
        var failedRemovals: Set<String> = []
        var failures = 0
        var counts: [String: Int] = [:]
        for operation in operations {
            var result = OperationResult(action: operation.action, queue: operation.queueName,
                                         printerID: operation.target?.owner.printerID,
                                         labelTypeID: operation.target?.owner.labelTypeID,
                                         status: dryRun ? "planned" : "ok")
            let owner = operation.target.map { target in
                target.owner.labelTypeID.map { "\(target.owner.printerID)/\($0)" } ?? target.owner.printerID
            }
            switch operation {
            case .keep(let name, let target):
                result.status = "unchanged"
                say("= \(name) (\(owner ?? "")): unverändert")
                if let previous = applied?.entry(printerID: target.owner.printerID, labelTypeID: target.owner.labelTypeID) {
                    records.append(previous)
                }
            case .create(let target), .reuse(_, let target, _), .updateDefaults(_, let target, _):
                var applySettings = true
                var replace = false
                var createdByManaged = true
                var label = "anlegen"
                switch operation {
                case .reuse(_, _, let apply):
                    applySettings = apply
                    createdByManaged = false
                    label = "vorhandene Warteschlange übernehmen"
                case .updateDefaults(_, _, let apply):
                    applySettings = apply
                    replace = true
                    createdByManaged = applied?.entry(printerID: target.owner.printerID,
                                                      labelTypeID: target.owner.labelTypeID)?.createdByManaged ?? false
                    label = apply ? "aktualisieren" : "Beschreibung aktualisieren (Einstellungen bleiben)"
                default:
                    break
                }
                result.applySettings = applySettings
                say("▸ \(operation.queueName) (\(owner ?? "")): \(label)")
                let request = installRequest(for: target, name: operation.queueName, applySettings: applySettings,
                                             replace: replace, ppdDirectory: ppdDirectory)
                var entry = ManagedAppliedRecord.Queue(printerID: target.owner.printerID, labelTypeID: target.owner.labelTypeID,
                                                       queueName: operation.queueName, fingerprint: target.fingerprint,
                                                       identity: target.identityFingerprint, createdByManaged: createdByManaged)
                do {
                    let plan = try await InstallCommands.installQueue(request, dryRun: dryRun, json: true)
                    result.commands = plan.commands
                    result.warnings = plan.warnings
                    for command in plan.commands { say("  $ " + InstallCommands.shellLine(command)) }
                    for warning in plan.warnings { say("  Hinweis: \(warning)") }
                } catch {
                    if error is CancellationError { throw error }
                    let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                    result.status = "failed"
                    result.message = message
                    failures += 1
                    entry.status = .failed
                    entry.fingerprint = ""
                    entry.message = message
                    let text = "  Fehlgeschlagen: " + message.replacingOccurrences(of: "\n", with: "\n  ")
                    log.add(text)
                    if !json { Console.err(text) }
                }
                records.append(entry)
            case .remove(let name):
                let command = [lpadmin, "-x", name]
                result.commands = [command]
                say("▸ \(name): entfernen (nicht mehr in der Konfiguration)")
                say("  $ " + InstallCommands.shellLine(command))
                if !dryRun {
                    let outcome = await runTool(command)
                    if let message = outcome {
                        result.status = "failed"
                        result.message = message
                        failures += 1
                        failedRemovals.insert(name.lowercased())
                        log.add("  Fehlgeschlagen: \(message)")
                        if !json { Console.err("  Fehlgeschlagen: \(message)") }
                    }
                }
            case .setDefault(let name):
                let command = [lpadmin, "-d", name]
                result.commands = [command]
                say("▸ \(name): als Standarddrucker festlegen")
                say("  $ " + InstallCommands.shellLine(command))
                let createFailed = summaryFailed(name, in: summary.operations)
                if createFailed {
                    result.status = "failed"
                    result.message = "Die Warteschlange wurde nicht eingerichtet."
                    failures += 1
                } else if !dryRun, let message = await runTool(command) {
                    result.status = "failed"
                    result.message = message
                    failures += 1
                    log.add("  Fehlgeschlagen: \(message)")
                    if !json { Console.err("  Fehlgeschlagen: \(message)") }
                }
            }
            counts[operation.action, default: 0] += result.status == "failed" ? 0 : 1
            summary.operations.append(result)
        }

        // 5. applied.json
        if !dryRun {
            let used = Set(records.map { $0.queueName.lowercased() })
            let owners = Set(targets.map { "\($0.owner.printerID.lowercased())/\($0.owner.labelTypeID?.lowercased() ?? "")" })
            for previous in applied?.queues ?? [] {
                let key = "\(previous.printerID.lowercased())/\(previous.labelTypeID?.lowercased() ?? "")"
                guard !owners.contains(key), !used.contains(previous.queueName.lowercased()) else { continue }
                // Nicht mehr vorgesehen: merken, solange die Warteschlange (noch) nicht entfernt ist.
                if !prune || failedRemovals.contains(previous.queueName.lowercased()) {
                    records.append(previous)
                }
            }
            let record = ManagedAppliedRecord(revision: config.revision, appliedAt: Date(), lwctlVersion: LabelWerkKitInfo.version,
                                              queues: records)
            do {
                try record.write(to: recordURL)
                summary.appliedRecord = recordURL.path
            } catch {
                let text = "„\(recordURL.path)“ konnte nicht geschrieben werden: \(error.localizedDescription)"
                log.add("Fehler: \(text)")
                if !json { Console.err("lwctl: \(text)") }
                failures += 1
            }
        }

        // 6. Zusammenfassung
        if !quiet {
            Console.out()
            if operations.isEmpty {
                Console.out("Keine verwalteten Warteschlangen.")
            }
        }
        let parts = [("create", "angelegt"), ("reuse", "übernommen"), ("update", "aktualisiert"), ("keep", "unverändert"),
                     ("remove", "entfernt"), ("setDefault", "Standarddrucker gesetzt")]
            .compactMap { key, word in counts[key].map { "\($0) \(word)" } }
        let line = (parts.isEmpty ? "nichts zu tun" : parts.joined(separator: ", ")) + (failures > 0 ? ", \(failures) fehlgeschlagen" : "")
        if dryRun {
            say("Probelauf – es wurde nichts geändert (geplant: \(line)).")
        } else {
            say("Fertig: \(line).")
        }
        return try complete(failures > 0 ? .queueFailed : .ok, summary: summary)
    }

    /// Ist die Warteschlange in einem früheren Schritt fehlgeschlagen?
    static func summaryFailed(_ name: String, in results: [OperationResult]) -> Bool {
        results.contains { $0.queue.caseInsensitiveCompare(name) == .orderedSame && $0.status == "failed" }
    }

    /// Führt ein Hilfsprogramm aus; `nil` bei Erfolg, sonst die Fehlermeldung.
    static func runTool(_ command: [String]) async -> String? {
        do {
            let result = try await ToolRunner.run(command[0], Array(command.dropFirst()))
            guard result.status == 0 else {
                return InstallCommands.failure(command, result, hint: nil).errorDescription
            }
            InstallCommands.relay(result.output)
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    /// Auftrag an ``InstallCommands/installQueue(_:dryRun:json:)`` für ein Ziel.
    static func installRequest(for target: ManagedQueueTarget, name: String, applySettings: Bool, replace: Bool,
                               ppdDirectory: String) -> InstallCommands.QueueInstallRequest {
        // Ein eigenes Format der Verwaltung (LabelSize) geht als Größe, ein Katalogformat als Format mit.
        let catalogStock = target.stock.flatMap { $0.id.hasPrefix(ManagedStockRef.customIDPrefix) ? nil : $0 }
        return InstallCommands.QueueInstallRequest(
            host: target.deviceHost, port: target.port,
            printerURI: ConnectionDescriptor.tcp(host: target.deviceHost, port: target.port).uriString,
            model: target.model, forceGeneric: target.modelID == nil, resolution: target.resolution, language: target.language,
            identity: nil, detected: false, labelSize: target.labelSize, stock: catalogStock, stockChecked: false,
            name: name, description: target.description, location: target.location, replace: replace,
            resume: applySettings ? target.settings.resumeAfterError : nil,
            reprint: applySettings ? target.settings.reprintAfterError : nil,
            setDefault: false, testPage: false, ppdDirectory: ppdDirectory,
            enforceSettings: applySettings ? target.settings : nil, keepExistingSettings: true, reuseSameDevice: false)
    }

    // MARK: - LaunchDaemon

    /// Inhalt von `/Library/LaunchDaemons/com.labelwerk.app.managed.plist`.
    static func watcherPlist(interval: Int) throws -> Data {
        let plist: [String: Any] = [
            "Label": watcherLabel,
            "ProgramArguments": [bundledLwctlPath, "managed", "apply", "--quiet", "--log", defaultLogPath],
            "WatchPaths": [ManagedConfiguration.devicePlistPath],
            "RunAtLoad": true,
            "StartInterval": interval,
            "ThrottleInterval": 60,
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func installWatcher(_ context: Context) async throws -> ExitCode {
        let interval = try context.arguments.int("interval", in: watcherIntervalRange) ?? defaultWatcherInterval
        let dryRun = context.arguments.has("dry-run")
        let data = try watcherPlist(interval: interval)
        let launchctl = ToolRunner.locate("launchctl", fallbacks: launchctlFallbacks)
        let bootout = [launchctl, "bootout", "system/\(watcherLabel)"]
        let bootstrap = [launchctl, "bootstrap", "system", watcherPlistPath]
        if dryRun {
            if context.json {
                try Console.json(WatcherResult(plist: watcherPlistPath, content: String(decoding: data, as: UTF8.self),
                                               commands: [bootout, bootstrap], dryRun: true))
            } else {
                Console.out("# \(watcherPlistPath) (root:wheel 0644)")
                Console.out(String(decoding: data, as: UTF8.self), terminator: "")
                Console.out("$ " + InstallCommands.shellLine(bootout) + "   # falls schon geladen")
                Console.out("$ " + InstallCommands.shellLine(bootstrap))
                Console.out("\nProbelauf – es wurde nichts eingerichtet.")
            }
            return .success
        }
        #if os(macOS)
        guard isRoot else {
            throw CLIError.usage("„lwctl managed install-watcher“ muss als root laufen (sudo).")
        }
        let url = URL(fileURLWithPath: watcherPlistPath)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
        do {
            try data.write(to: temporary)
            try FileManager.default.setAttributes([.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0],
                                                  ofItemAtPath: temporary.path)
            if rename(temporary.path, url.path) != 0 { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw CLIError.failure("„\(watcherPlistPath)“ konnte nicht geschrieben werden: \(error.localizedDescription)")
        }
        // Vor dem Ersetzen entladen (schlägt fehl, wenn er noch nicht geladen war – das ist in Ordnung).
        _ = try? await ToolRunner.run(bootout[0], Array(bootout.dropFirst()))
        if !context.json { Console.out("$ " + InstallCommands.shellLine(bootstrap)) }
        if let message = await runTool(bootstrap) { throw CLIError.failure(message) }
        if context.json {
            try Console.json(WatcherResult(plist: watcherPlistPath, content: String(decoding: data, as: UTF8.self),
                                           commands: [bootout, bootstrap], dryRun: false))
        } else {
            Console.out("Der Dienst \(watcherLabel) ist eingerichtet: Er wendet die Konfiguration an, sobald sich das "
                        + "Intune-Profil ändert, beim Start und alle \(interval / 60) Minuten.")
        }
        return .success
        #else
        throw CLIError.usage("„lwctl managed install-watcher“ gibt es nur auf macOS (launchd). Unter Linux nur mit --dry-run.")
        #endif
    }

    struct WatcherResult: Encodable {
        var plist: String
        var content: String?
        var commands: [[String]]
        var dryRun: Bool
    }

    static func removeWatcher(_ context: Context) async throws -> ExitCode {
        let dryRun = context.arguments.has("dry-run")
        let launchctl = ToolRunner.locate("launchctl", fallbacks: launchctlFallbacks)
        let bootout = [launchctl, "bootout", "system/\(watcherLabel)"]
        let remove = ["/bin/rm", "-f", watcherPlistPath]
        if dryRun {
            if context.json {
                try Console.json(WatcherResult(plist: watcherPlistPath, content: nil, commands: [bootout, remove], dryRun: true))
            } else {
                Console.out("$ " + InstallCommands.shellLine(bootout))
                Console.out("$ " + InstallCommands.shellLine(remove))
                Console.out("\nProbelauf – es wurde nichts entfernt.")
            }
            return .success
        }
        #if os(macOS)
        guard isRoot else {
            throw CLIError.usage("„lwctl managed remove-watcher“ muss als root laufen (sudo).")
        }
        if !context.json { Console.out("$ " + InstallCommands.shellLine(bootout)) }
        _ = try? await ToolRunner.run(bootout[0], Array(bootout.dropFirst()))
        if FileManager.default.fileExists(atPath: watcherPlistPath) {
            do {
                try FileManager.default.removeItem(atPath: watcherPlistPath)
            } catch {
                throw CLIError.failure("„\(watcherPlistPath)“ konnte nicht entfernt werden: \(error.localizedDescription)")
            }
        }
        if context.json {
            try Console.json(WatcherResult(plist: watcherPlistPath, content: nil, commands: [bootout, remove], dryRun: false))
        } else {
            Console.out("Der Dienst \(watcherLabel) ist entfernt.")
        }
        return .success
        #else
        throw CLIError.usage("„lwctl managed remove-watcher“ gibt es nur auf macOS (launchd). Unter Linux nur mit --dry-run.")
        #endif
    }
}
