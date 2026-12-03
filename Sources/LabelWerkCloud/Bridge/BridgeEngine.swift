import Foundation

/// Abhängigkeiten der Brücke (produktiv oder nachgebildet).
public struct BridgeEnvironment: Sendable {
    public var transport: any HTTPTransport
    public var endpoints: UPEndpoints
    public var clock: any CloudClock
    public var keyFactory: any RSAKeyFactory
    public var secrets: any SecretStore
    public var sink: any PrintSink
    public var inspector: any LocalQueueInspector
    public var logger: any BridgeLogger

    public init(transport: any HTTPTransport, endpoints: UPEndpoints, clock: any CloudClock = SystemClock(),
                keyFactory: any RSAKeyFactory, secrets: any SecretStore, sink: any PrintSink,
                inspector: any LocalQueueInspector, logger: any BridgeLogger) {
        self.transport = transport
        self.endpoints = endpoints
        self.clock = clock
        self.keyFactory = keyFactory
        self.secrets = secrets
        self.sink = sink
        self.inspector = inspector
        self.logger = logger
    }
}

/// Der Dienst der Universal-Print-Brücke: je veröffentlichter Registrierung ein Abrufzyklus
/// (Get-Jobs → Fetch-Job → Acknowledge-Job → Fetch-Document → `lp` → Update-Job-Status) und
/// die Überwachung der lokalen Aufträge.
///
/// Wiederanlauf über `jobs.json`: Ein Auftrag in `acknowledged` ohne lokalen Auftrag wird erneut
/// abgerufen (beim zweiten Fehlschlag abgebrochen), `submitted` weiter überwacht. Ein Auftrag in
/// `submitted` oder `finished` wird nie erneut gedruckt.
public actor BridgeEngine {

    public let store: BridgeStore
    public let environment: BridgeEnvironment
    public let daemonVersion: String
    private var effective: EffectiveBridgeConfiguration

    /// Laufzeitzustand je Cloud-Drucker.
    struct Worker {
        var provider: DeviceTokenProvider?
        var schedule: PollSchedule
        var nextPoll: Date
        var capabilitiesFingerprint: String?
        var capabilitiesSentAt: Date?
        var lastPoll: Date?
        var lastJob: Date?
        var state: BridgeStatus.PrinterState = .active
        var message: String?
    }

    private var workers: [String: Worker] = [:]
    private var requestID: UInt32 = 0
    /// Registrierungen, die gerade laufen (Zustand für `status.json`).
    var pendingRegistrations: [String: BridgeStatus.Printer] = [:]
    /// Zustand der App-Anfragen.
    var requestStatuses: [BridgeStatus.Request] = []
    var daemonError: String?
    private var lastStatusData: Data?
    private var lastStatusWrite: Date?
    private var queueCache: (queues: [PublishedQueueCandidate], at: Date)?

    /// Größtes angenommenes Dokument.
    public static let maximumDocumentBytes = 50 * 1024 * 1024
    /// Fähigkeiten spätestens nach dieser Zeit erneut senden.
    public static let capabilitiesRefresh: TimeInterval = 6 * 3600

    public init(store: BridgeStore, environment: BridgeEnvironment, configuration: EffectiveBridgeConfiguration,
                daemonVersion: String) {
        self.store = store
        self.environment = environment
        self.effective = configuration
        self.daemonVersion = daemonVersion
    }

    public var configuration: EffectiveBridgeConfiguration { effective }

    public func updateConfiguration(_ configuration: EffectiveBridgeConfiguration) {
        if configuration != effective {
            effective = configuration
            for key in workers.keys { workers[key]?.schedule.base = pollBase }
        }
    }

    var pollBase: Double { effective.configuration?.clampedPollInterval ?? BridgeConfiguration.defaultPollInterval }

    func nextRequestID() -> UInt32 {
        requestID = requestID &+ 1
        if requestID == 0 { requestID = 1 }
        return requestID
    }

    // MARK: - Ablauf

    /// Ein Abrufzyklus für jeden veröffentlichten Drucker, danach eine Überwachungsrunde
    /// (`labelwerk-up serve --once`).
    public func runOnce() async {
        let registrations = (try? store.loadBridge().registrations) ?? []
        for registration in registrations where registration.published {
            await cycle(registration)
        }
        await monitorOnce()
        await writeStatus(force: true)
    }

    /// Dauerbetrieb bis zum Abbruch der Task. `requests` wird alle 2 s ausgewertet.
    public func run(processRequests: Bool = true,
                    configurationProvider: (@Sendable () -> EffectiveBridgeConfiguration)? = nil) async {
        let clock = environment.clock
        var nextMonitor = clock.now()
        var nextRequests = clock.now()
        var nextConfiguration = clock.now().addingTimeInterval(60)
        environment.logger.info("Universal-Print-Brücke gestartet (Version \(daemonVersion)).")
        while !Task.isCancelled {
            let now = clock.now()
            if let configurationProvider, now >= nextConfiguration {
                updateConfiguration(configurationProvider())
                nextConfiguration = now.addingTimeInterval(60)
            }
            if processRequests, now >= nextRequests {
                await processPendingRequests(allowRegistration: true)
                nextRequests = now.addingTimeInterval(2)
            }
            if isOperational {
                let registrations = (try? store.loadBridge().registrations) ?? []
                for registration in registrations where registration.published {
                    let due = workers[registration.cloudDeviceID]?.nextPoll ?? now
                    if clock.now() >= due { await cycle(registration) }
                }
                if clock.now() >= nextMonitor {
                    await monitorOnce()
                    nextMonitor = clock.now().addingTimeInterval(3)
                }
            }
            await writeStatus(force: false)
            try? await clock.sleep(seconds: 1)
        }
        environment.logger.info("Universal-Print-Brücke beendet.")
    }

    /// Einstellungen vorhanden, gültig und eingeschaltet?
    var isOperational: Bool {
        guard let configuration = effective.configuration else { return false }
        return configuration.enabled && configuration.isValid
    }

    // MARK: - Abrufzyklus

    func worker(for registration: BridgeRegistration) -> Worker {
        if let worker = workers[registration.cloudDeviceID] { return worker }
        let worker = Worker(schedule: PollSchedule(base: pollBase), nextPoll: environment.clock.now())
        workers[registration.cloudDeviceID] = worker
        return worker
    }

    /// Lädt Schlüssel und Zertifikat und legt den Tokenanbieter an.
    func provider(for registration: BridgeRegistration) throws -> DeviceTokenProvider {
        if let provider = workers[registration.cloudDeviceID]?.provider { return provider }
        guard let keyData = try environment.secrets.get(account: registration.keyAccount),
              let certificate = try environment.secrets.get(account: registration.certificateAccount) else {
            throw CloudError.registrationInvalid("Schlüssel oder Zertifikat fehlen.")
        }
        guard let tokenURL = URL(string: registration.deviceTokenURL) else {
            throw CloudError.configuration("Ungültige Tokenadresse der Registrierung.")
        }
        let key = try environment.keyFactory.load(pkcs1: keyData)
        let credentials = DeviceCredentials(cloudDeviceID: registration.cloudDeviceID, deviceTokenURL: tokenURL,
                                            mcpResourceID: registration.mcpResourceID, clientID: registration.clientID,
                                            redirectURI: registration.redirectURI, certificateDER: certificate, key: key)
        let provider = DeviceTokenProvider(credentials: credentials, transport: environment.transport,
                                           clock: environment.clock)
        workers[registration.cloudDeviceID, default: Worker(schedule: PollSchedule(base: pollBase),
                                                            nextPoll: environment.clock.now())].provider = provider
        return provider
    }

    /// Ergebnis eines Zyklus.
    public enum CycleOutcome: Sendable, Equatable {
        case idle
        case processedJobs(Int)
        case skipped(String)
        case failed(String)
    }

    /// Ein Abruf für einen Drucker.
    @discardableResult
    public func cycle(_ registration: BridgeRegistration) async -> CycleOutcome {
        let clock = environment.clock
        var state = worker(for: registration)
        if state.state == .needsReregistration {
            return .skipped("Registrierung ungültig")
        }
        guard let target = registration.infraTarget else {
            setWorker(registration) { $0.state = .tokenError; $0.message = "Ungültige Druckadresse der Registrierung." }
            return .failed("Ungültige Druckadresse")
        }
        let outcome: CycleOutcome
        do {
            let provider = try provider(for: registration)
            let candidate = await queue(named: registration.queueName)
            try await sendCapabilitiesIfNeeded(registration, candidate: candidate, target: target, provider: provider)
            if let candidate, candidate.state != 5, candidate.isAcceptingJobs {
                let processed = try await fetchJobs(registration, target: target, provider: provider)
                try await checkCloudCancellations(registration, target: target, provider: provider)
                outcome = processed > 0 ? .processedJobs(processed) : .idle
                setWorker(registration) {
                    $0.state = .active
                    $0.message = registration.certNotAfter.flatMap { BridgeEngine.certificateWarning($0, now: clock.now()) }
                    $0.schedule.recordSuccess(activity: processed > 0, now: clock.now())
                    if processed > 0 { $0.lastJob = clock.now() }
                }
            } else {
                let reason = candidate == nil
                    ? "Die Warteschlange „\(registration.queueName)“ fehlt auf diesem Mac."
                    : "Die Warteschlange „\(registration.queueName)“ ist angehalten – Aufträge warten in Universal Print."
                setWorker(registration) {
                    $0.state = .offline
                    $0.message = reason
                    $0.schedule.recordSuccess(activity: false, now: clock.now())
                }
                outcome = .skipped(reason)
            }
        } catch let error as CloudError {
            outcome = .failed(error.description)
            handle(error, registration: registration)
        } catch {
            outcome = .failed(error.localizedDescription)
            handle(CloudError.network(error.localizedDescription), registration: registration)
        }
        state = workers[registration.cloudDeviceID] ?? state
        state.lastPoll = clock.now()
        state.nextPoll = clock.now().addingTimeInterval(state.schedule.nextDelay(now: clock.now()))
        let finalState = state
        setWorker(registration) {
            $0.lastPoll = finalState.lastPoll
            $0.nextPoll = finalState.nextPoll
        }
        return outcome
    }

    private func handle(_ error: CloudError, registration: BridgeRegistration) {
        switch error {
        case .registrationInvalid:
            environment.logger.error("\(registration.queueName): \(error.description)")
            setWorker(registration) {
                $0.state = .needsReregistration
                $0.message = error.description
                $0.provider = nil
            }
        case .oauth:
            environment.logger.warning("\(registration.queueName): \(error.description)")
            setWorker(registration) {
                $0.state = .tokenError
                $0.message = error.description
                $0.schedule.recordFailure()
            }
        default:
            environment.logger.warning("\(registration.queueName): \(error.description)")
            setWorker(registration) {
                $0.message = error.description
                $0.schedule.recordFailure()
            }
        }
    }

    private func setWorker(_ registration: BridgeRegistration, _ change: (inout Worker) -> Void) {
        var worker = workers[registration.cloudDeviceID]
            ?? Worker(schedule: PollSchedule(base: pollBase), nextPoll: environment.clock.now())
        change(&worker)
        workers[registration.cloudDeviceID] = worker
    }

    /// Vergisst den Laufzeitzustand eines Druckers (nach dem Entfernen der Registrierung).
    func removeWorker(_ cloudDeviceID: String) {
        workers[cloudDeviceID] = nil
    }

    /// Laufzeitzustand eines Druckers (Tests).
    public func printerState(cloudDeviceID: String) -> BridgeStatus.PrinterState? {
        workers[cloudDeviceID]?.state
    }

    /// Nächste geplante Wartezeit eines Druckers (Tests, Statusanzeige).
    public func nextDelay(cloudDeviceID: String) -> Double? {
        guard let worker = workers[cloudDeviceID] else { return nil }
        return worker.schedule.nextDelay(now: environment.clock.now())
    }

    /// Warteschlangen (30 s zwischengespeichert).
    func queue(named name: String) async -> PublishedQueueCandidate? {
        let now = environment.clock.now()
        if let cache = queueCache, now.timeIntervalSince(cache.at) < 30 {
            return cache.queues.first { $0.name == name }
        }
        let queues = await environment.inspector.labelWerkQueues()
        queueCache = (queues, now)
        return queues.first { $0.name == name }
    }

    /// Verwirft die zwischengespeicherte Warteschlangenliste.
    public func invalidateQueues() {
        queueCache = nil
    }

    static func certificateWarning(_ notAfter: Date, now: Date) -> String? {
        let days = Int(notAfter.timeIntervalSince(now) / 86_400)
        guard days < X509Info.warningDays else { return nil }
        if days < 0 { return "Das Gerätezertifikat ist abgelaufen – bitte neu registrieren." }
        return "Das Gerätezertifikat läuft in \(days) Tagen ab – bitte rechtzeitig neu registrieren."
    }

    // MARK: IPP

    /// Sendet eine IPP-Nachricht mit dem Gerätetoken; nach HTTP 401 einmal mit neuem Token.
    func ipp(_ message: IPPMessage, target: INFRATarget, provider: DeviceTokenProvider,
             timeout: TimeInterval = 60) async throws -> IPPMessage {
        var attempt = 0
        while true {
            let token = try await provider.token()
            let request = HTTPRequest(method: "POST", url: target.httpURL,
                                      headers: ["Content-Type": "application/ipp", "Accept": "application/ipp",
                                                "Authorization": "Bearer \(token)"],
                                      body: IPPCodec.encode(message), timeout: timeout)
            let response = try await environment.transport.send(request)
            if response.status == 401, attempt == 0 {
                attempt += 1
                await provider.invalidate()
                continue
            }
            guard response.status == 200 else {
                throw CloudError.http(status: response.status, message: "Universal Print")
            }
            let decoded: IPPMessage
            do {
                decoded = try IPPCodec.decode(response.body)
            } catch {
                throw CloudError.invalidResponse("\(error)")
            }
            return decoded
        }
    }

    /// Wie ``ipp(_:target:provider:timeout:)``, verlangt aber einen IPP-Erfolgsstatus.
    func ippChecked(_ message: IPPMessage, target: INFRATarget, provider: DeviceTokenProvider,
                    timeout: TimeInterval = 60) async throws -> IPPMessage {
        let response = try await ipp(message, target: target, provider: provider, timeout: timeout)
        guard response.isSuccess else {
            throw CloudError.ipp(status: response.code, message: response.statusMessage ?? "")
        }
        return response
    }

    func sendCapabilitiesIfNeeded(_ registration: BridgeRegistration, candidate: PublishedQueueCandidate?,
                                  target: INFRATarget, provider: DeviceTokenProvider, force: Bool = false) async throws {
        let formats = effective.configuration?.documentFormats ?? ["application/pdf"]
        var queue = (candidate ?? PublishedQueueCandidate(name: registration.queueName, description: registration.displayName,
                                                           deviceURI: "", labelSize: nil, state: 5,
                                                           stateReasons: ["offline-report"], isAcceptingJobs: false))
            .publishedQueue(displayName: registration.displayName)
        if candidate == nil { queue.printerState = 5 }
        let attributes = PrinterCapabilities.capabilityAttributes(for: queue, documentFormats: formats)
        let fingerprint = PrinterCapabilities.fingerprint(attributes)
        let worker = worker(for: registration)
        let now = environment.clock.now()
        let stale = worker.capabilitiesSentAt.map { now.timeIntervalSince($0) >= BridgeEngine.capabilitiesRefresh } ?? true
        guard force || stale || worker.capabilitiesFingerprint != fingerprint else { return }
        _ = try await ippChecked(INFRARequests.updateOutputDeviceAttributes(target, attributes: attributes,
                                                                            requestID: nextRequestID()),
                                 target: target, provider: provider)
        setWorker(registration) {
            $0.capabilitiesFingerprint = fingerprint
            $0.capabilitiesSentAt = now
        }
    }

    /// Fähigkeiten sofort neu senden (Anfrage `refreshCapabilities`).
    public func refreshCapabilities(queue: String) async throws {
        guard let registration = try store.loadBridge().registration(queue: queue) else {
            throw CloudError.configuration("„\(queue)“ ist nicht registriert.")
        }
        guard let target = registration.infraTarget else { throw CloudError.configuration("Ungültige Druckadresse.") }
        invalidateQueues()
        let provider = try provider(for: registration)
        try await sendCapabilitiesIfNeeded(registration, candidate: await self.queue(named: queue), target: target,
                                           provider: provider, force: true)
    }

    // MARK: Aufträge

    func fetchJobs(_ registration: BridgeRegistration, target: INFRATarget, provider: DeviceTokenProvider) async throws
        -> Int {
        let response = try await ippChecked(INFRARequests.getJobs(target, requestID: nextRequestID()),
                                            target: target, provider: provider)
        let summaries = INFRAResponses.jobs(in: response)
        var jobs = store.loadJobs()
        var processed = 0
        // Wiederanlauf: bestätigte Aufträge ohne lokalen Auftrag.
        for record in jobs.jobs where record.cloudDeviceID == registration.cloudDeviceID
            && (record.phase == .acknowledged || record.phase == .fetched)
            && !summaries.contains(where: { $0.jobID == record.jobID }) {
            try await process(jobID: record.jobID, registration: registration, target: target, provider: provider,
                              jobs: &jobs)
            processed += 1
        }
        for summary in summaries {
            if let state = summary.state, state.isFinal { continue }
            let key = "\(registration.cloudDeviceID)#\(summary.jobID)"
            if let existing = jobs.jobs.first(where: { $0.key == key }), existing.phase.isPrintedOrFinal { continue }
            try await process(jobID: summary.jobID, registration: registration, target: target, provider: provider,
                              jobs: &jobs)
            processed += 1
        }
        return processed
    }

    private func save(_ jobs: BridgeJobsFile) {
        do {
            try store.saveJobs(jobs)
        } catch {
            environment.logger.error("jobs.json: \(error)")
        }
    }

    private func upsert(_ record: BridgeJobRecord, into jobs: inout BridgeJobsFile) {
        if let index = jobs.jobs.firstIndex(where: { $0.key == record.key }) {
            jobs.jobs[index] = record
        } else {
            jobs.jobs.append(record)
        }
        save(jobs)
    }

    /// Ein Auftrag von Fetch-Job bis zur Übergabe an CUPS.
    func process(jobID: Int32, registration: BridgeRegistration, target: INFRATarget, provider: DeviceTokenProvider,
                 jobs: inout BridgeJobsFile) async throws {
        let clock = environment.clock
        let key = "\(registration.cloudDeviceID)#\(jobID)"
        var record: BridgeJobRecord
        if let existing = jobs.jobs.first(where: { $0.key == key }), existing.phase == .acknowledged {
            record = existing
        } else {
            let fetched = try await ippChecked(INFRARequests.fetchJob(target, jobID: jobID, requestID: nextRequestID()),
                                               target: target, provider: provider)
            let ticket = INFRAResponses.ticket(in: fetched, jobID: jobID)
            record = BridgeJobRecord(cloudDeviceID: registration.cloudDeviceID, jobID: jobID, queue: registration.queueName,
                                     title: ticket.name, user: ticket.user, copies: ticket.copies,
                                     documentFormat: ticket.documentFormat, phase: .fetched, received: clock.now(),
                                     updated: clock.now())
            upsert(record, into: &jobs)
            _ = try await ippChecked(INFRARequests.acknowledgeJob(target, jobID: jobID, requestID: nextRequestID()),
                                     target: target, provider: provider)
            record.phase = .acknowledged
            record.updated = clock.now()
            upsert(record, into: &jobs)
            environment.logger.info("\(registration.queueName): Auftrag \(jobID) angenommen (\(record.copies) Kopie(n)).")
        }

        // Dokument abrufen.
        let document: IPPMessage
        do {
            document = try await ippChecked(INFRARequests.fetchDocument(target, jobID: jobID, requestID: nextRequestID()),
                                            target: target, provider: provider, timeout: 300)
        } catch {
            let attempts = (record.fetchAttempts ?? 0) + 1
            record.fetchAttempts = attempts
            record.updated = clock.now()
            upsert(record, into: &jobs)
            if attempts >= 2 {
                try await finish(&record, state: .aborted, reasons: ["document-access-error"],
                                 message: "Das Dokument konnte nicht abgerufen werden.", target: target,
                                 provider: provider, jobs: &jobs)
                return
            }
            throw error
        }
        let format = INFRAResponses.documentFormat(in: document) ?? record.documentFormat
        let data = document.data
        let isPDF = data.starts(with: Data("%PDF".utf8))
        let formatOK = (format == nil || format == "application/pdf" || format == "application/octet-stream") && isPDF
        guard formatOK else {
            try await finish(&record, state: .aborted, reasons: ["document-format-error"],
                             message: "Nur PDF-Dokumente werden unterstützt (\(format ?? "unbekannt")). Dokumentkonvertierung in Universal Print einschalten.",
                             target: target, provider: provider, jobs: &jobs)
            return
        }
        guard data.count <= BridgeEngine.maximumDocumentBytes else {
            try await finish(&record, state: .aborted, reasons: ["job-data-insufficient"],
                             message: "Das Dokument ist größer als 50 MB.", target: target, provider: provider,
                             jobs: &jobs)
            return
        }

        // An CUPS übergeben.
        let spool = store.spoolFile(cloudDeviceID: registration.cloudDeviceID, jobID: jobID)
        let local: LocalJobID
        do {
            try store.writeSpool(data, to: spool)
            defer { try? FileManager.default.removeItem(at: spool) }
            local = try await environment.sink.submit(pdf: spool, queue: registration.queueName, copies: record.copies,
                                                      title: record.title, user: record.user)
        } catch {
            try? FileManager.default.removeItem(at: spool)
            let message = (error as? CloudError)?.description ?? error.localizedDescription
            try await finish(&record, state: .aborted, reasons: ["aborted-by-system"], message: message,
                             target: target, provider: provider, jobs: &jobs)
            return
        }
        try? FileManager.default.removeItem(at: spool)
        record.phase = .submitted
        record.localJobID = local.description
        record.updated = clock.now()
        upsert(record, into: &jobs)
        environment.logger.info("\(registration.queueName): Auftrag \(jobID) an CUPS übergeben (\(local)).")
        try await report(&record, state: .processing, reasons: ["job-queued"], target: target, provider: provider,
                         jobs: &jobs)
    }

    /// Meldet einen Zustand (und merkt ihn sich).
    private func report(_ record: inout BridgeJobRecord, state: IPPJobState, reasons: [String], message: String? = nil,
                        target: INFRATarget, provider: DeviceTokenProvider, jobs: inout BridgeJobsFile) async throws {
        let text = message ?? JobStateMapping.message(state: state, reasons: reasons)
        _ = try await ippChecked(INFRARequests.updateJobStatus(target, jobID: record.jobID, state: state, reasons: reasons,
                                                               message: text, requestID: nextRequestID()),
                                 target: target, provider: provider)
        record.reportedState = state.rawValue
        record.reportedReasons = reasons
        record.message = text
        record.updated = environment.clock.now()
        if state.isFinal { record.phase = .finished }
        upsert(record, into: &jobs)
    }

    private func finish(_ record: inout BridgeJobRecord, state: IPPJobState, reasons: [String], message: String,
                        target: INFRATarget, provider: DeviceTokenProvider, jobs: inout BridgeJobsFile) async throws {
        environment.logger.warning("\(record.queue): Auftrag \(record.jobID): \(message)")
        try await report(&record, state: state, reasons: reasons, message: message, target: target, provider: provider,
                         jobs: &jobs)
    }

    /// In der Cloud abgebrochene Aufträge lokal abbrechen.
    func checkCloudCancellations(_ registration: BridgeRegistration, target: INFRATarget,
                                 provider: DeviceTokenProvider) async throws {
        var jobs = store.loadJobs()
        for record in jobs.jobs where record.cloudDeviceID == registration.cloudDeviceID && record.phase == .submitted {
            let response = try await ipp(INFRARequests.getJobAttributes(target, jobID: record.jobID,
                                                                        requestID: nextRequestID()),
                                         target: target, provider: provider)
            guard response.isSuccess else { continue }
            let state = INFRAResponses.jobState(in: response).state
            guard state == .canceled || state == .aborted else { continue }
            if let local = record.localJobID.flatMap(LocalJobID.init) {
                await environment.sink.cancel(local)
            }
            var updated = record
            updated.phase = .finished
            updated.reportedState = IPPJobState.canceled.rawValue
            updated.reportedReasons = ["job-canceled-by-user"]
            updated.message = "In Universal Print abgebrochen"
            updated.updated = environment.clock.now()
            upsert(updated, into: &jobs)
            environment.logger.info("\(registration.queueName): Auftrag \(record.jobID) in Universal Print abgebrochen.")
        }
    }

    // MARK: Überwachung

    /// Prüft alle übergebenen Aufträge und meldet geänderte Zustände (Endzustände genau einmal).
    public func monitorOnce() async {
        var jobs = store.loadJobs()
        let registrations = (try? store.loadBridge().registrations) ?? []
        for record in jobs.jobs where record.phase == .submitted {
            guard let registration = registrations.first(where: { $0.cloudDeviceID == record.cloudDeviceID }),
                  let target = registration.infraTarget,
                  let local = record.localJobID.flatMap(LocalJobID.init) else { continue }
            do {
                let localState = try await environment.sink.state(of: local)
                let mapped = JobStateMapping.map(localState)
                guard mapped.state.rawValue != record.reportedState || mapped.reasons != record.reportedReasons else {
                    continue
                }
                let provider = try provider(for: registration)
                var updated = record
                try await report(&updated, state: mapped.state, reasons: mapped.reasons, target: target,
                                 provider: provider, jobs: &jobs)
                environment.logger.info("\(record.queue): Auftrag \(record.jobID): \(updated.message ?? "")")
            } catch {
                environment.logger.warning("\(record.queue): Zustand von Auftrag \(record.jobID) unbekannt: \(error)")
            }
        }
    }

    // MARK: - Status

    /// Aktueller Zustand für `status.json`.
    public func status() -> BridgeStatus {
        let bridge = (try? store.loadBridge()) ?? BridgeFile()
        let configuration = effective.configuration
        var daemonState: BridgeStatus.DaemonState = .running
        var message: String?
        if let daemonError {
            daemonState = .error
            message = daemonError
        } else if let configuration {
            if !configuration.enabled {
                daemonState = .disabled
                message = "Die Universal-Print-Brücke ist ausgeschaltet."
            } else if !configuration.isValid {
                daemonState = .misconfigured
                message = configuration.problems().joined(separator: " ")
            }
        } else {
            daemonState = .misconfigured
            message = "Die Brücke ist noch nicht eingerichtet (labelwerk-up configure)."
        }
        var printers: [BridgeStatus.Printer] = []
        for registration in bridge.registrations {
            let worker = workers[registration.cloudDeviceID]
            var state = worker?.state ?? .active
            if !registration.published { state = .paused }
            printers.append(BridgeStatus.Printer(
                queue: registration.queueName, displayName: registration.displayName,
                cloudDeviceID: registration.cloudDeviceID, published: registration.published, state: state,
                lastPoll: worker?.lastPoll, lastJob: worker?.lastJob, certNotAfter: registration.certNotAfter,
                message: worker?.message
                    ?? registration.certNotAfter.flatMap { BridgeEngine.certificateWarning($0, now: environment.clock.now()) }))
        }
        for (queue, pending) in pendingRegistrations.sorted(by: { $0.key < $1.key })
        where !printers.contains(where: { $0.queue == queue }) {
            printers.append(pending)
        }
        let jobs = store.loadJobs().jobs.sorted { $0.received > $1.received }.prefix(50).map(\.statusJob)
        return BridgeStatus(daemonVersion: daemonVersion, pid: ProcessInfo.processInfo.processIdentifier,
                            updatedAt: environment.clock.now(), state: daemonState, message: message,
                            tenant: configuration?.tenant, clientID: configuration?.clientID,
                            managed: effective.isManaged, printers: printers, jobs: Array(jobs),
                            requests: Array(requestStatuses.suffix(20)))
    }

    /// Schreibt `status.json` bei Änderungen, höchstens alle 2 s (mit `force` sofort).
    public func writeStatus(force: Bool) async {
        let now = environment.clock.now()
        var current = status()
        let comparable: Data? = {
            current.updatedAt = Date(timeIntervalSince1970: 0)
            return try? current.encoded()
        }()
        current.updatedAt = now
        let changed = comparable != lastStatusData
        let due = lastStatusWrite.map { now.timeIntervalSince($0) >= 2 } ?? true
        guard force || (changed && due) || (lastStatusWrite.map { now.timeIntervalSince($0) >= 30 } ?? true) else {
            return
        }
        do {
            try store.writeStatus(current)
            lastStatusData = comparable
            lastStatusWrite = now
        } catch {
            environment.logger.error("status.json: \(error)")
        }
    }
}
