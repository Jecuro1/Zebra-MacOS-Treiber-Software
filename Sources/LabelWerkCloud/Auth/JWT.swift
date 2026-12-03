import Foundation

/// JSON Web Token in kompakter Form (RFC 7519), signiert mit RS256.
public enum JWT {

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }

    /// JSON mit sortierten Schlüsseln (stabile Ausgabe), ohne maskierte Schrägstriche.
    static func json(_ object: [String: String], arrays: [String: [String]] = [:]) throws -> Data {
        var merged: [String: Any] = object
        for (key, value) in arrays { merged[key] = value }
        return try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// `header.claims.signature` mit RS256.
    ///
    /// - Parameter certificateChain: DER-Zertifikate für `x5c` (Base64, nicht base64url).
    public static func signRS256(claims: [String: String], certificateChain: [Data],
                                 key: any RSAPrivateKey) throws -> String {
        var arrays: [String: [String]] = [:]
        if !certificateChain.isEmpty { arrays["x5c"] = certificateChain.map { $0.base64EncodedString() } }
        let header = try json(["alg": "RS256", "typ": "JWT"], arrays: arrays)
        let body = try json(claims)
        let signingInput = base64URL(header) + "." + base64URL(body)
        let signature = try key.signSHA256(Data(signingInput.utf8))
        return signingInput + "." + base64URL(signature)
    }

    /// Ein zerlegtes Token (für den nachgebildeten Dienst und Tests).
    public struct Decoded: Sendable {
        public var header: [String: String]
        public var x5c: [Data]
        public var claims: [String: String]
        public var signingInput: Data
        public var signature: Data
    }

    /// Zerlegt ein Token, ohne die Signatur zu prüfen.
    public static func decode(_ token: String) -> Decoded? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = base64URLDecode(String(parts[0])),
              let claimsData = base64URLDecode(String(parts[1])),
              let signature = base64URLDecode(String(parts[2])),
              let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any],
              let claims = (try? JSONSerialization.jsonObject(with: claimsData)) as? [String: Any]
        else { return nil }
        var headerStrings: [String: String] = [:]
        for (key, value) in header { if let text = value as? String { headerStrings[key] = text } }
        var claimStrings: [String: String] = [:]
        for (key, value) in claims {
            if let text = value as? String { claimStrings[key] = text } else { claimStrings[key] = "\(value)" }
        }
        let x5c = ((header["x5c"] as? [String]) ?? []).compactMap { Data(base64Encoded: $0) }
        return Decoded(header: headerStrings, x5c: x5c, claims: claimStrings,
                       signingInput: Data("\(parts[0]).\(parts[1])".utf8), signature: signature)
    }
}
