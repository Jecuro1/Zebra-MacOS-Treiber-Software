import Foundation

/// Alles, was ein registrierter Drucker für seinen Gerätetoken braucht.
public struct DeviceCredentials: Sendable {
    public var cloudDeviceID: String
    public var deviceTokenURL: URL
    public var mcpResourceID: String
    public var clientID: String
    public var redirectURI: String
    public var certificateDER: Data
    public var key: any RSAPrivateKey

    public init(cloudDeviceID: String, deviceTokenURL: URL, mcpResourceID: String, clientID: String,
                redirectURI: String, certificateDER: Data, key: any RSAPrivateKey) {
        self.cloudDeviceID = cloudDeviceID
        self.deviceTokenURL = deviceTokenURL
        self.mcpResourceID = mcpResourceID
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.certificateDER = certificateDER
        self.key = key
    }
}

/// Gerätetoken eines registrierten Druckers – ohne Benutzer, nur mit Zertifikat und Schlüssel:
///
/// 1. `grant_type=srv_challenge` → `Nonce`;
/// 2. JWT (RS256, `x5c` = Gerätezertifikat) mit `request_nonce`, `grant_type=device_token`,
///    `resource`, `client_id`, `redirect_uri`, `iss` = Cloud-Geräte-ID;
/// 3. `grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&request=<jwt>` → Zugriffstoken.
///
/// Der Token bleibt im Speicher und wird bis 5 Minuten vor Ablauf wiederverwendet.
public actor DeviceTokenProvider {
    public let credentials: DeviceCredentials
    private let transport: any HTTPTransport
    private let clock: any CloudClock
    private var cached: (token: String, validUntil: Date)?
    /// Anzahl der vom Dienst geholten Token (Tests).
    public private(set) var fetchCount = 0

    /// Sicherheitsabstand vor dem Ablauf.
    public static let refreshMargin: TimeInterval = 300

    public init(credentials: DeviceCredentials, transport: any HTTPTransport, clock: any CloudClock = SystemClock()) {
        self.credentials = credentials
        self.transport = transport
        self.clock = clock
    }

    /// Gültiger Token (aus dem Zwischenspeicher oder neu geholt).
    public func token() async throws -> String {
        if let cached, clock.now() < cached.validUntil {
            return cached.token
        }
        return try await fetch()
    }

    /// Verwirft den Token (nach HTTP 401 vom Druckdienst).
    public func invalidate() {
        cached = nil
    }

    private func fetch() async throws -> String {
        let nonce = try await challenge()
        let claims = [
            "request_nonce": nonce,
            "grant_type": "device_token",
            "resource": credentials.mcpResourceID,
            "client_id": credentials.clientID,
            "redirect_uri": credentials.redirectURI,
            "iss": credentials.cloudDeviceID,
        ]
        let jwt = try JWT.signRS256(claims: claims, certificateChain: [credentials.certificateDER], key: credentials.key)
        let request = DeviceCodeFlow.formRequest(credentials.deviceTokenURL, [
            ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
            ("request", jwt),
        ])
        let response = try await transport.send(request)
        let json = response.jsonObject
        guard response.isSuccess, let json, let token = JSONValues.string(json["access_token"]) else {
            throw DeviceTokenProvider.error(from: response)
        }
        let lifetime = Double(JSONValues.int(json["expires_in"]) ?? 3600)
        let validUntil = clock.now().addingTimeInterval(max(0, lifetime - DeviceTokenProvider.refreshMargin))
        cached = (token, validUntil)
        fetchCount += 1
        return token
    }

    private func challenge() async throws -> String {
        let request = DeviceCodeFlow.formRequest(credentials.deviceTokenURL, [
            ("grant_type", "srv_challenge"),
            ("windows_api_version", "2.0"),
        ])
        let response = try await transport.send(request)
        guard response.isSuccess, let json = response.jsonObject else {
            throw DeviceTokenProvider.error(from: response)
        }
        guard let nonce = JSONValues.string(json["Nonce"]) ?? JSONValues.string(json["nonce"]) else {
            throw CloudError.invalidResponse("Nonce fehlt")
        }
        return nonce
    }

    /// `invalid_grant` mit `device_authentication_failed` → ``CloudError/registrationInvalid(_:)``.
    static func error(from response: HTTPResponse) -> CloudError {
        let json = response.jsonObject ?? [:]
        let code = (json["error"] as? String) ?? ""
        let details = [json["error_description"], json["suberror"], json["error_codes"]]
            .compactMap { $0.map { "\($0)" } }.joined(separator: " ").lowercased()
        if code == "invalid_grant" && details.contains("device_authentication_failed") {
            return .registrationInvalid("Das Gerätezertifikat wurde abgelehnt.")
        }
        if !code.isEmpty { return DeviceCodeFlow.oauthError(response) }
        return .http(status: response.status, message: "Gerätetoken nicht erhalten")
    }
}
