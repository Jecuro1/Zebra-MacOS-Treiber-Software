import Foundation

/// Angaben aus einem X.509-Zertifikat (DER): Gültigkeit und Subjekt – für die Warnung vor dem
/// Ablauf des Gerätezertifikats. Die Signatur wird nicht geprüft.
public struct X509Info: Sendable, Equatable {
    public var notBefore: Date
    public var notAfter: Date
    public var subjectCN: String?
    public var spki: Data?

    /// Warnung so viele Tage vor dem Ablauf.
    public static let warningDays = 30

    public init(notBefore: Date, notAfter: Date, subjectCN: String?, spki: Data?) {
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.subjectCN = subjectCN
        self.spki = spki
    }

    /// Liest ein Zertifikat (DER, auch PEM-Text in Data).
    public static func parse(_ data: Data) throws -> X509Info {
        var der = data
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN"),
           let decoded = RSAKeyEncoding.der(fromPEM: text) {
            der = decoded
        }
        let certificate = try DER.parse(der).children()
        guard let tbs = try certificate.first?.children() else { throw CloudError.crypto("Zertifikat ist ungültig") }
        // tbsCertificate: [0] version (optional), serial, signature, issuer, validity, subject, spki …
        var index = 0
        if let first = tbs.first, first.tag == 0xA0 { index = 1 }
        guard tbs.count >= index + 6 else { throw CloudError.crypto("Zertifikat ist ungültig") }
        let validity = try tbs[index + 3].children()
        guard validity.count == 2, let notBefore = validity[0].dateValue, let notAfter = validity[1].dateValue else {
            throw CloudError.crypto("Gültigkeit des Zertifikats ist ungültig")
        }
        return X509Info(notBefore: notBefore, notAfter: notAfter, subjectCN: commonName(inName: tbs[index + 4]),
                        spki: tbs[index + 5].encoded)
    }

    /// Läuft das Zertifikat bald (innerhalb von ``warningDays``) ab?
    public func expiresSoon(now: Date = Date()) -> Bool {
        notAfter.timeIntervalSince(now) < Double(X509Info.warningDays) * 86_400
    }

    /// CN aus einem X.501-Namen.
    static func commonName(inName node: DER.Node) -> String? {
        guard let sets = try? node.children() else { return nil }
        for set in sets {
            for attribute in (try? set.children()) ?? [] {
                guard let pair = try? attribute.children(), pair.count == 2,
                      pair[0].oidString == DER.OID.commonName else { continue }
                return pair[1].stringValue
            }
        }
        return nil
    }
}
