import Foundation

/// Anfragen der App (`requests/*.json`).
extension BridgeEngine {

    /// Wertet die offenen Anfragen aus. Registrierungen laufen im Hintergrund weiter (die
    /// Anmeldung dauert Minuten); ohne `allowRegistration` bleiben sie liegen.
    public func processPendingRequests(allowRegistration: Bool) async {
        for (url, request) in store.pendingRequests() {
            let id = request?.id ?? url.deletingPathExtension().lastPathComponent
            if requestStatuses.contains(where: { $0.id == id && $0.state == .running }) { continue }
            guard let request else {
                setRequest(id, .failed, "Die Anfrage ist ungültig.")
                store.removeRequest(at: url)
                continue
            }
            if request.action == .register && !allowRegistration { continue }
            setRequest(id, .running, nil)
            do {
                let message = try await handle(request, file: url)
                if request.action != .register {
                    setRequest(id, .done, message)
                    store.removeRequest(at: url)
                }
            } catch {
                let message = (error as? CloudError)?.description ?? error.localizedDescription
                setRequest(id, .failed, message)
                store.removeRequest(at: url)
                environment.logger.warning("Anfrage \(request.action.rawValue): \(message)")
            }
        }
        await writeStatus(force: true)
    }

    func setRequest(_ id: String, _ state: BridgeStatus.RequestState, _ message: String?) {
        requestStatuses.removeAll { $0.id == id }
        requestStatuses.append(BridgeStatus.Request(id: id, state: state, message: message))
        if requestStatuses.count > 50 { requestStatuses.removeFirst(requestStatuses.count - 50) }
    }

    private func requireQueue(_ request: BridgeRequest) throws -> String {
        guard let queue = request.queue?.trimmingCharacters(in: .whitespaces), !queue.isEmpty else {
            throw CloudError.configuration("Die Anfrage nennt keine Warteschlange.")
        }
        return queue
    }

    private func handle(_ request: BridgeRequest, file: URL) async throws -> String? {
        let workflow = RegistrationWorkflow(environment: environment, store: store)
        switch request.action {
        case .publish:
            let queue = try requireQueue(request)
            try workflow.setPublished(true, queue: queue)
            return "„\(queue)“ ist freigegeben."
        case .unpublish:
            let queue = try requireQueue(request)
            try workflow.setPublished(false, queue: queue)
            return "„\(queue)“ ist pausiert."
        case .unregister:
            let queue = try requireQueue(request)
            let removed = try workflow.unregister(queue: queue)
            forgetWorker(removed.cloudDeviceID)
            return "„\(queue)“ wurde entfernt. Den Drucker im Universal-Print-Portal löschen."
        case .refreshCapabilities:
            let queue = try requireQueue(request)
            try await refreshCapabilities(queue: queue)
            return "Fähigkeiten von „\(queue)“ wurden aktualisiert."
        case .configure:
            return try configure(request)
        case .register:
            let queue = try requireQueue(request)
            guard let configuration = self.configuration.configuration else {
                throw CloudError.configuration("Die Brücke ist noch nicht eingerichtet.")
            }
            invalidateQueues()
            guard let candidate = await self.queue(named: queue) else {
                throw CloudError.configuration("Die Warteschlange „\(queue)“ gibt es auf diesem Mac nicht.")
            }
            startRegistration(candidate: candidate, displayName: request.name, configuration: configuration,
                              requestID: request.id, file: file)
            return nil
        }
    }

    private func configure(_ request: BridgeRequest) throws -> String {
        guard !self.configuration.isManaged else {
            throw CloudError.configuration("Die Einstellungen werden von Ihrer IT (Intune) verwaltet.")
        }
        var updated = self.configuration.configuration ?? BridgeConfiguration(tenant: "", clientID: "")
        if let tenant = request.tenant { updated.tenant = tenant.trimmingCharacters(in: .whitespaces) }
        if let clientID = request.clientID { updated.clientID = clientID.trimmingCharacters(in: .whitespaces) }
        if let redirect = request.redirectURI, !redirect.isEmpty { updated.redirectURI = redirect }
        if let poll = request.pollInterval { updated.pollInterval = poll }
        let problems = updated.problems()
        guard problems.isEmpty else { throw CloudError.configuration(problems.joined(separator: " ")) }
        try store.updateBridge { $0.configuration = updated }
        updateConfiguration(EffectiveBridgeConfiguration(configuration: updated, isManaged: false, issues: []))
        return "Einstellungen gespeichert."
    }

    func forgetWorker(_ cloudDeviceID: String) {
        removeWorker(cloudDeviceID)
    }

    /// Startet die Registrierung im Hintergrund; der Gerätecode erscheint in `status.json`.
    func startRegistration(candidate: PublishedQueueCandidate, displayName: String?,
                           configuration: BridgeConfiguration, requestID: String, file: URL) {
        let name = (displayName?.isEmpty == false) ? displayName! : candidate.description
        pendingRegistrations[candidate.name] = BridgeStatus.Printer(queue: candidate.name, displayName: name,
                                                                    state: .registering)
        let workflow = RegistrationWorkflow(environment: environment, store: store)
        let store = self.store
        Task {
            do {
                _ = try await workflow.register(queue: candidate, displayName: name, configuration: configuration) { event in
                    await self.registrationProgress(queue: candidate.name, displayName: name, event: event)
                }
                await self.registrationFinished(queue: candidate.name, requestID: requestID, error: nil)
            } catch {
                let message = (error as? CloudError)?.description ?? error.localizedDescription
                await self.registrationFinished(queue: candidate.name, requestID: requestID, error: message)
            }
            store.removeRequest(at: file)
        }
    }

    func registrationProgress(queue: String, displayName: String, event: RegistrationWorkflow.Event) async {
        var printer = pendingRegistrations[queue]
            ?? BridgeStatus.Printer(queue: queue, displayName: displayName, state: .registering)
        switch event {
        case .signInRequired(let code, let uri, let expires, _):
            printer.state = .waitingForAdmin
            printer.userCode = code
            printer.verificationURI = uri
            printer.codeExpiresAt = expires
            printer.message = "Anmeldung als Druckeradministrator erforderlich."
        case .signedIn, .registering:
            printer.state = .registering
            printer.userCode = nil
            printer.verificationURI = nil
            printer.codeExpiresAt = nil
            printer.message = "Registrierung läuft …"
        case .completed:
            printer.state = .active
            printer.userCode = nil
            printer.message = nil
        }
        pendingRegistrations[queue] = printer
        await writeStatus(force: true)
    }

    func registrationFinished(queue: String, requestID: String, error: String?) async {
        pendingRegistrations[queue] = nil
        setRequest(requestID, error == nil ? .done : .failed, error ?? "„\(queue)“ ist registriert.")
        if let error { environment.logger.warning("Registrierung von „\(queue)“: \(error)") }
        await writeStatus(force: true)
    }
}
