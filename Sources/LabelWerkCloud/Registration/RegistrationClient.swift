import Foundation

/// Ergebnis einer erfolgreichen Registrierung.
public struct RegistrationResult: Sendable, Equatable {
    public var cloudDeviceID: String
    public var certificateDER: Data
    public var printServiceURL: URL
    public var notificationURL: URL?
    public var mcpResourceID: String
    public var deviceTokenURL: URL
    public var printerClientID: String?
    public var printerRedirectURI: String?

    public init(cloudDeviceID: String, certificateDER: Data, printServiceURL: URL, notificationURL: URL?,
                mcpResourceID: String, deviceTokenURL: URL, printerClientID: String? = nil,
                printerRedirectURI: String? = nil) {
        self.cloudDeviceID = cloudDeviceID
        self.certificateDER = certificateDER
        self.printServiceURL = printServiceURL
        self.notificationURL = notificationURL
        self.mcpResourceID = mcpResourceID
        self.deviceTokenURL = deviceTokenURL
        self.printerClientID = printerClientID
        self.printerRedirectURI = printerRedirectURI
    }

    /// Nachsichtiges Lesen der 200-Antwort: Schlüssel auch verschachtelt und in Varianten
    /// (`print_svc_url`/`printServiceUrl`, Zertifikat als Base64-DER oder PEM).
    public static func decode(_ json: [String: Any]) throws -> RegistrationResult {
        func string(_ names: String...) -> String? { JSONValues.string(JSONValues.find(names, in: json)) }
        func url(_ names: String...) -> URL? {
            JSONValues.string(JSONValues.find(names, in: json)).flatMap { URL(string: $0) }
        }
        guard let cloudID = string("cloud_device_id", "cloudDeviceId", "printer_id", "id") else {
            throw CloudError.invalidResponse("cloud_device_id fehlt")
        }
        guard let certificateText = string("certificate", "device_certificate", "cert"),
              let certificate = certificateText.contains("-----BEGIN")
                ? RSAKeyEncoding.der(fromPEM: certificateText)
                : Data(base64Encoded: certificateText, options: .ignoreUnknownCharacters)
        else {
            throw CloudError.invalidResponse("Gerätezertifikat fehlt")
        }
        guard let printURL = url("print_svc_url", "printServiceUrl", "print_service_url") else {
            throw CloudError.invalidResponse("print_svc_url fehlt")
        }
        guard let tokenURL = url("device_token_url", "deviceTokenUrl", "token_url") else {
            throw CloudError.invalidResponse("device_token_url fehlt")
        }
        let resource = string("mcp_svc_resource_id", "mcp_resource_id", "mcpSvcResourceId", "resource_id")
            ?? "https://print.print.microsoft.com"
        return RegistrationResult(
            cloudDeviceID: cloudID, certificateDER: certificate, printServiceURL: printURL,
            notificationURL: url("notification_svc_url", "notification_url", "notificationUrl"),
            mcpResourceID: resource, deviceTokenURL: tokenURL,
            printerClientID: string("printer_client_id", "client_id", "clientId"),
            printerRedirectURI: string("printer_redirect_uri", "redirect_uri", "redirectUri"))
    }
}

/// Registriert einen virtuellen Drucker beim Universal-Print-Registrierungsdienst.
public struct RegistrationClient: Sendable {
    public let transport: any HTTPTransport
    public let endpoints: UPEndpoints
    public let clock: any CloudClock
    /// Höchstdauer des Wartens auf den Abschluss.
    public var timeout: TimeInterval = 600

    public init(transport: any HTTPTransport, endpoints: UPEndpoints, clock: any CloudClock = SystemClock()) {
        self.transport = transport
        self.endpoints = endpoints
        self.clock = clock
    }

    /// Inhalt der Registrierungsanfrage.
    public static func requestBody(name: String, manufacturer: String, model: String, deviceID: UUID,
                                   csr: String, transportKey: String) -> [String: Any] {
        [
            "name": name,
            "manufacturer": manufacturer,
            "model": model,
            "device_id": deviceID.uuidString.lowercased(),
            "device_type": "printer",
            "has_physical_device": false,
            "device_capabilities": ["print"],
            "preferred_lang": "de-de",
            "certificate_request": [
                "type": "pkcs10",
                "data": csr,
                "transport_key": transportKey,
            ],
        ]
    }

    /// Registriert und wartet auf das Ergebnis (202 → warten, 200 → fertig).
    public func register(adminToken: AdminToken, name: String, manufacturer: String = "Zebra Technologies",
                         model: String, deviceID: UUID, csr: String, transportKey: String) async throws
        -> RegistrationResult {
        let body = RegistrationClient.requestBody(name: name, manufacturer: manufacturer, model: model,
                                                  deviceID: deviceID, csr: csr, transportKey: transportKey)
        let request = HTTPRequest(
            method: "POST", url: endpoints.register,
            headers: ["Authorization": "Bearer \(adminToken.accessToken)", "Content-Type": "application/json",
                      "Accept": "application/json"],
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        let response = try await transport.send(request)
        if response.status == 200, let json = response.jsonObject, JSONValues.find(["cloud_device_id"], in: json) != nil {
            return try RegistrationResult.decode(json)
        }
        guard response.status == 202 || response.status == 200 || response.status == 201,
              let json = response.jsonObject,
              let registrationID = JSONValues.string(json["registration_id"]) ?? JSONValues.string(json["registrationId"])
        else {
            throw RegistrationClient.error(from: response)
        }
        var interval = Double(JSONValues.int(json["interval"]) ?? 5)
        let deadline = clock.now().addingTimeInterval(timeout)
        while clock.now() < deadline {
            try await clock.sleep(seconds: max(1, interval))
            var components = URLComponents(url: endpoints.register, resolvingAgainstBaseURL: false)
            var items = components?.queryItems ?? []
            items.append(URLQueryItem(name: "registration_id", value: registrationID))
            components?.queryItems = items
            guard let pollURL = components?.url else { throw CloudError.configuration("Ungültige Registrierungsadresse") }
            let poll = HTTPRequest(method: "GET", url: pollURL,
                                   headers: ["Authorization": "Bearer \(adminToken.accessToken)",
                                             "Accept": "application/json"])
            let result = try await transport.send(poll)
            switch result.status {
            case 200:
                guard let json = result.jsonObject else { throw CloudError.invalidResponse("Registrierung ohne Inhalt") }
                return try RegistrationResult.decode(json)
            case 202:
                if let next = JSONValues.int(result.jsonObject?["interval"]) { interval = Double(next) }
                if let retry = result.header("Retry-After").flatMap({ Int($0) }) { interval = Double(retry) }
                continue
            default:
                throw RegistrationClient.error(from: result)
            }
        }
        throw CloudError.registrationTimeout
    }

    static func error(from response: HTTPResponse) -> CloudError {
        let json = response.jsonObject ?? [:]
        let errorObject = json["error"] as? [String: Any]
        let code = (json["error"] as? String) ?? JSONValues.string(errorObject?["code"])
            ?? JSONValues.string(json["code"]) ?? ""
        let message = JSONValues.string(json["error_description"]) ?? JSONValues.string(errorObject?["message"])
            ?? JSONValues.string(json["message"]) ?? ""
        if !code.isEmpty { return .registrationFailed(code: code, message: message) }
        return .http(status: response.status, message: message)
    }
}
