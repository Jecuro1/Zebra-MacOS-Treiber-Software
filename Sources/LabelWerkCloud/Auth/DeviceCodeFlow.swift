import Foundation

/// Gerätecode für die Anmeldung eines Administrators (RFC 8628).
public struct DeviceCodeChallenge: Sendable, Equatable {
    /// Geheimer Gerätecode – nie speichern oder protokollieren.
    public var deviceCode: String
    /// Kurzer Code, den der Administrator eingibt (z. B. `ABCD-EFGH`).
    public var userCode: String
    public var verificationURI: String
    public var expiresIn: Int
    public var interval: Int
    public var message: String
    public var issuedAt: Date

    public var expiresAt: Date { issuedAt.addingTimeInterval(Double(expiresIn)) }

    public init(deviceCode: String, userCode: String, verificationURI: String, expiresIn: Int, interval: Int,
                message: String, issuedAt: Date) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresIn = expiresIn
        self.interval = interval
        self.message = message
        self.issuedAt = issuedAt
    }

    /// Deutscher Hinweis für das Terminal.
    public var germanInstruction: String {
        "Öffnen Sie \(verificationURI) und geben Sie den Code \(userCode) ein. Melden Sie sich mit einem Konto mit der Rolle Druckeradministrator an."
    }
}

/// Zugriffstoken eines Administrators. Lebt nur im Speicher für die Dauer einer Registrierung
/// und wird nie auf die Platte geschrieben; ``description`` verrät den Token nicht.
public struct AdminToken: Sendable, CustomStringConvertible {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String

    public init(accessToken: String, refreshToken: String?, expiresAt: Date, scope: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }

    public var description: String { "AdminToken(scope: \(scope), gültig bis \(expiresAt))" }
}

/// Gerätecode-Ablauf gegen Microsoft Entra ID.
public struct DeviceCodeFlow: Sendable {
    public let transport: any HTTPTransport
    public let endpoints: UPEndpoints
    public let clock: any CloudClock

    public init(transport: any HTTPTransport, endpoints: UPEndpoints, clock: any CloudClock = SystemClock()) {
        self.transport = transport
        self.endpoints = endpoints
        self.clock = clock
    }

    /// Mandant (GUID oder Domäne) prüfen – er wird Teil des Pfads.
    public static func isValidTenant(_ tenant: String) -> Bool {
        guard !tenant.isEmpty, tenant.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        return tenant.unicodeScalars.allSatisfy { allowed.contains($0) } && !tenant.hasPrefix(".")
            && !tenant.hasPrefix("-") && !tenant.contains("..")
    }

    func url(tenant: String, _ path: String) throws -> URL {
        guard DeviceCodeFlow.isValidTenant(tenant) else {
            throw CloudError.configuration("Ungültiger Mandant „\(tenant)“ (Tenant-ID oder Domäne erwartet).")
        }
        return endpoints.loginBase.appendingPathComponent(tenant).appendingPathComponent("oauth2/v2.0")
            .appendingPathComponent(path)
    }

    static func formRequest(_ url: URL, _ fields: [(String, String)]) -> HTTPRequest {
        HTTPRequest(method: "POST", url: url,
                    headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
                    body: FormEncoding.encode(fields))
    }

    /// Fordert einen Gerätecode an.
    public func start(tenant: String, clientID: String, scope: String) async throws -> DeviceCodeChallenge {
        let request = DeviceCodeFlow.formRequest(try url(tenant: tenant, "devicecode"),
                                                 [("client_id", clientID), ("scope", scope)])
        let response = try await transport.send(request)
        guard response.isSuccess, let json = response.jsonObject else {
            throw DeviceCodeFlow.oauthError(response)
        }
        guard let deviceCode = json["device_code"] as? String, let userCode = json["user_code"] as? String else {
            throw CloudError.invalidResponse("Gerätecode fehlt")
        }
        let verification = (json["verification_uri"] as? String) ?? (json["verification_url"] as? String)
            ?? "https://microsoft.com/devicelogin"
        return DeviceCodeChallenge(
            deviceCode: deviceCode, userCode: userCode, verificationURI: verification,
            expiresIn: JSONValues.int(json["expires_in"]) ?? 900,
            interval: max(1, JSONValues.int(json["interval"]) ?? 5),
            message: (json["message"] as? String) ?? "", issuedAt: clock.now())
    }

    /// Wartet, bis sich ein Administrator angemeldet hat (`authorization_pending`, `slow_down` +5 s,
    /// `expired_token`, `authorization_declined`).
    public func poll(_ challenge: DeviceCodeChallenge, tenant: String, clientID: String,
                     scope: String) async throws -> AdminToken {
        let tokenURL = try url(tenant: tenant, "token")
        var interval = Double(challenge.interval)
        while true {
            if clock.now() >= challenge.expiresAt { throw CloudError.deviceCodeExpired }
            try await clock.sleep(seconds: interval)
            let request = DeviceCodeFlow.formRequest(tokenURL, [
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                ("client_id", clientID),
                ("device_code", challenge.deviceCode),
            ])
            let response = try await transport.send(request)
            if response.isSuccess, let json = response.jsonObject {
                return try DeviceCodeFlow.token(from: json, scope: scope, now: clock.now())
            }
            let code = (response.jsonObject?["error"] as? String) ?? ""
            switch code {
            case "authorization_pending":
                continue
            case "slow_down":
                interval += 5
            case "expired_token", "code_expired":
                throw CloudError.deviceCodeExpired
            case "authorization_declined", "access_denied":
                throw CloudError.authorizationDeclined
            default:
                throw DeviceCodeFlow.oauthError(response)
            }
        }
    }

    /// Tauscht den Aktualisierungstoken gegen einen Token für einen anderen Bereich (Graph-Freigabe).
    public func refresh(_ token: AdminToken, tenant: String, clientID: String, scope: String) async throws -> AdminToken {
        guard let refreshToken = token.refreshToken else {
            throw CloudError.configuration("Für diesen Schritt ist eine neue Anmeldung nötig.")
        }
        let request = DeviceCodeFlow.formRequest(try url(tenant: tenant, "token"), [
            ("grant_type", "refresh_token"),
            ("client_id", clientID),
            ("refresh_token", refreshToken),
            ("scope", scope),
        ])
        let response = try await transport.send(request)
        guard response.isSuccess, let json = response.jsonObject else { throw DeviceCodeFlow.oauthError(response) }
        return try DeviceCodeFlow.token(from: json, scope: scope, now: clock.now())
    }

    static func token(from json: [String: Any], scope: String, now: Date) throws -> AdminToken {
        guard let access = json["access_token"] as? String, !access.isEmpty else {
            throw CloudError.invalidResponse("Zugriffstoken fehlt")
        }
        let lifetime = JSONValues.int(json["expires_in"]) ?? 3600
        return AdminToken(accessToken: access, refreshToken: json["refresh_token"] as? String,
                          expiresAt: now.addingTimeInterval(Double(lifetime)),
                          scope: (json["scope"] as? String) ?? scope)
    }

    /// OAuth-Fehler aus einer Antwort (ohne Token oder Codes).
    static func oauthError(_ response: HTTPResponse) -> CloudError {
        guard let json = response.jsonObject, let code = json["error"] as? String else {
            return .http(status: response.status, message: "")
        }
        let description = ((json["error_description"] as? String) ?? "")
            .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return .oauth(code: code, message: description)
    }
}

/// Nachsichtiges Lesen von JSON-Werten (Zahlen auch als Text).
enum JSONValues {
    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as Int: return number
        case let number as Double: return Int(number)
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    /// Sucht einen Schlüssel (ohne Rücksicht auf Groß-/Kleinschreibung, `_` und `-`) auch in
    /// verschachtelten Objekten, z. B. `services.print_svc_url`.
    static func find(_ names: [String], in object: Any?, depth: Int = 0) -> Any? {
        guard depth < 5, let dictionary = object as? [String: Any] else { return nil }
        func normalize(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        }
        let wanted = Set(names.map(normalize))
        for (key, value) in dictionary where wanted.contains(normalize(key)) {
            return value
        }
        for key in dictionary.keys.sorted() {
            if let nested = find(names, in: dictionary[key], depth: depth + 1) { return nested }
        }
        return nil
    }
}
