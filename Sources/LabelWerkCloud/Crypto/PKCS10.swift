import Foundation

/// PKCS#10-Zertifikatsanforderung (RFC 2986) für die Registrierung.
public enum PKCS10 {

    /// CSR (DER): Version 0, Subjekt `CN=<subjectCN>`, SPKI rsaEncryption, leere Attribute `[0]`,
    /// signiert mit sha256WithRSAEncryption.
    public static func certificationRequest(subjectCN: String, key: any RSAPrivateKey) throws -> Data {
        let info = certificationRequestInfo(subjectCN: subjectCN, spki: key.publicKeySPKI)
        let signature = try key.signSHA256(info)
        return DER.sequence([
            info,
            DER.algorithm(DER.OID.sha256WithRSAEncryption),
            DER.bitString(signature),
        ])
    }

    /// `CertificationRequestInfo` (der signierte Teil).
    public static func certificationRequestInfo(subjectCN: String, spki: Data) -> Data {
        DER.sequence([
            DER.integer(0),
            name(commonName: subjectCN),
            spki,
            DER.context(0, constructed: true, Data()),
        ])
    }

    /// X.501-Name mit nur einem CN.
    public static func name(commonName: String) -> Data {
        DER.sequence([
            DER.set([DER.sequence([DER.oid(DER.OID.commonName), DER.utf8String(commonName)])]),
        ])
    }

    /// Base64 ohne PEM-Kopfzeilen (Feld `certificate_request.data`).
    public static func base64(_ der: Data) -> String { der.base64EncodedString() }

    /// `transport_key`: Base64 der SPKI.
    public static func transportKey(for key: any RSAPrivateKey) -> String {
        key.publicKeySPKI.base64EncodedString()
    }

    /// Teile einer CSR (für den nachgebildeten Dienst und Tests).
    public struct Parsed: Sendable, Equatable {
        public var info: Data
        public var subjectCN: String?
        public var spki: Data
        public var signature: Data
    }

    /// Liest eine CSR (ohne die Signatur zu prüfen).
    public static func parse(_ der: Data) throws -> Parsed {
        let parts = try DER.parse(der).children()
        guard parts.count == 3, let signature = parts[2].bitStringContent else {
            throw CloudError.crypto("CSR ist ungültig")
        }
        let info = try parts[0].children()
        guard info.count >= 3 else { throw CloudError.crypto("CSR ist ungültig") }
        let cn = X509Info.commonName(inName: info[1])
        return Parsed(info: parts[0].encoded, subjectCN: cn, spki: info[2].encoded, signature: signature)
    }
}
