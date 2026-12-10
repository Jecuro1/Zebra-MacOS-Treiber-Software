import Foundation

/// Registrierung einer Warteschlange als Cloud-Drucker: Administrator-Anmeldung mit Gerätecode,
/// Schlüssel erzeugen, CSR, Registrierung, Schlüssel und Zertifikat ablegen, `bridge.json`.
/// Von `labelwerk-up register` und vom Dienst (Anfrage der App) verwendet.
public struct RegistrationWorkflow: Sendable {

    /// Fortschritt (für Terminal, `--json-events` und `status.json`).
    public enum Event: Sendable, Equatable {
        case signInRequired(userCode: String, verificationURI: String, expiresAt: Date, message: String)
        case signedIn
        case registering
        case completed(cloudDeviceID: String)

        /// JSON-Zeile für `--json-events` (der Gerätecode ist hier nötig, die App zeigt ihn an).
        public var jsonLine: String {
            var object: [String: Any]
            switch self {
            case .signInRequired(let code, let uri, let expires, let message):
                object = ["event": "signInRequired", "userCode": code, "verificationURI": uri,
                          "expiresAt": ISO8601DateFormatter().string(from: expires), "message": message]
            case .signedIn:
                object = ["event": "signedIn"]
            case .registering:
                object = ["event": "registering"]
            case .completed(let id):
                object = ["event": "completed", "cloudDeviceID": id]
            }
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
                ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    public let environment: BridgeEnvironment
    public let store: BridgeStore

    public init(environment: BridgeEnvironment, store: BridgeStore) {
        self.environment = environment
        self.store = store
    }

    /// Registriert `queue`. Eine bestehende Registrierung derselben Warteschlange muss vorher
    /// entfernt werden.
    public func register(queue: PublishedQueueCandidate, displayName: String?, configuration: BridgeConfiguration,
                         publish: Bool = true,
                         progress: @Sendable (Event) async -> Void) async throws -> BridgeRegistration {
        let problems = configuration.problems()
        guard problems.isEmpty else { throw CloudError.configuration(problems.joined(separator: " ")) }
        if try store.loadBridge().registration(queue: queue.name) != nil {
            throw CloudError.configuration("„\(queue.name)“ ist bereits registriert. Zuerst: labelwerk-up unregister --queue \(queue.name)")
        }
        let name = (displayName?.isEmpty == false ? displayName! : queue.description)
        let flow = DeviceCodeFlow(transport: environment.transport, endpoints: environment.endpoints,
                                  clock: environment.clock)
        let scope = environment.endpoints.printScope + " offline_access"
        let challenge = try await flow.start(tenant: configuration.tenant, clientID: configuration.clientID, scope: scope)
        await progress(.signInRequired(userCode: challenge.userCode, verificationURI: challenge.verificationURI,
                                       expiresAt: challenge.expiresAt, message: challenge.germanInstruction))
        let token = try await flow.poll(challenge, tenant: configuration.tenant, clientID: configuration.clientID,
                                        scope: scope)
        await progress(.signedIn)

        let key = try environment.keyFactory.generate2048()
        let deviceID = UUID()
        let csr = try PKCS10.certificationRequest(subjectCN: deviceID.uuidString.lowercased(), key: key)
        await progress(.registering)
        let client = RegistrationClient(transport: environment.transport, endpoints: environment.endpoints,
                                        clock: environment.clock)
        let result = try await client.register(adminToken: token, name: name, model: queue.makeAndModel,
                                               deviceID: deviceID, csr: PKCS10.base64(csr),
                                               transportKey: PKCS10.transportKey(for: key))
        let notAfter = (try? X509Info.parse(result.certificateDER))?.notAfter
        let registration = BridgeRegistration(
            queueName: queue.name, displayName: name, cloudDeviceID: result.cloudDeviceID,
            deviceID: deviceID.uuidString.lowercased(), printServiceURL: result.printServiceURL.absoluteString,
            notificationURL: result.notificationURL?.absoluteString, mcpResourceID: result.mcpResourceID,
            deviceTokenURL: result.deviceTokenURL.absoluteString,
            clientID: result.printerClientID ?? configuration.clientID,
            redirectURI: result.printerRedirectURI ?? configuration.redirectURI, certNotAfter: notAfter,
            registeredAt: environment.clock.now(), published: publish)
        try environment.secrets.put(try key.exportPKCS1(), account: registration.keyAccount)
        try environment.secrets.put(result.certificateDER, account: registration.certificateAccount)
        try store.updateBridge { file in
            file.registrations.removeAll { $0.queueName == queue.name }
            file.registrations.append(registration)
        }
        environment.logger.info("„\(queue.name)“ als Cloud-Drucker \(result.cloudDeviceID) registriert.")
        await progress(.completed(cloudDeviceID: result.cloudDeviceID))
        return registration
    }

    /// Entfernt die lokale Registrierung samt Schlüssel und Zertifikat.
    @discardableResult
    public func unregister(queue: String) throws -> BridgeRegistration {
        var removed: BridgeRegistration?
        try store.updateBridge { file in
            removed = file.registration(queue: queue)
            file.registrations.removeAll { $0.queueName == queue }
        }
        guard let removed else { throw CloudError.configuration("„\(queue)“ ist nicht registriert.") }
        try? environment.secrets.delete(account: removed.keyAccount)
        try? environment.secrets.delete(account: removed.certificateAccount)
        return removed
    }

    /// Veröffentlicht oder pausiert eine Registrierung.
    public func setPublished(_ published: Bool, queue: String) throws {
        var found = false
        try store.updateBridge { file in
            for index in file.registrations.indices where file.registrations[index].queueName == queue {
                file.registrations[index].published = published
                found = true
            }
        }
        guard found else { throw CloudError.configuration("„\(queue)“ ist nicht registriert.") }
    }
}
