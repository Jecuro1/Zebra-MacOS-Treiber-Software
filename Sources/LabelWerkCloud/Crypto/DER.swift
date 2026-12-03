import Foundation

/// Minimales ASN.1-DER zum Schreiben und Lesen (PKCS#10, SPKI, PKCS#1, X.509-Gültigkeit).
public enum DER {

    public enum Tag {
        public static let boolean: UInt8 = 0x01
        public static let integer: UInt8 = 0x02
        public static let bitString: UInt8 = 0x03
        public static let octetString: UInt8 = 0x04
        public static let null: UInt8 = 0x05
        public static let oid: UInt8 = 0x06
        public static let utf8String: UInt8 = 0x0C
        public static let printableString: UInt8 = 0x13
        public static let ia5String: UInt8 = 0x16
        public static let utcTime: UInt8 = 0x17
        public static let generalizedTime: UInt8 = 0x18
        public static let sequence: UInt8 = 0x30
        public static let set: UInt8 = 0x31
    }

    /// Bekannte Objektkennungen.
    public enum OID {
        public static let rsaEncryption = "1.2.840.113549.1.1.1"
        public static let sha256WithRSAEncryption = "1.2.840.113549.1.1.11"
        public static let commonName = "2.5.4.3"
        public static let organizationName = "2.5.4.10"
    }

    // MARK: Schreiben

    /// TLV mit beliebigem Tag.
    public static func element(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(length(content.count))
        out.append(content)
        return out
    }

    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    public static func sequence(_ items: [Data]) -> Data {
        element(Tag.sequence, items.reduce(into: Data()) { $0.append($1) })
    }

    public static func set(_ items: [Data]) -> Data {
        // DER verlangt sortierte SET-OF-Elemente.
        let sorted = items.sorted { $0.lexicographicallyPrecedes($1) }
        return element(Tag.set, sorted.reduce(into: Data()) { $0.append($1) })
    }

    /// INTEGER aus vorzeichenlosen Big-Endian-Bytes (führende Nullen entfernt, ggf. 0x00 vorangestellt).
    public static func integer(unsigned bytes: Data) -> Data {
        var trimmed = Array(bytes.drop { $0 == 0 })
        if trimmed.isEmpty { trimmed = [0] }
        if trimmed[0] & 0x80 != 0 { trimmed.insert(0, at: 0) }
        return element(Tag.integer, Data(trimmed))
    }

    public static func integer(_ value: Int) -> Data {
        var bytes: [UInt8] = []
        var remaining = value
        repeat {
            bytes.insert(UInt8(truncatingIfNeeded: remaining), at: 0)
            remaining >>= 8
        } while remaining != 0 && remaining != -1
        if value >= 0, bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        if value < 0, bytes[0] & 0x80 == 0 { bytes.insert(0xFF, at: 0) }
        return element(Tag.integer, Data(bytes))
    }

    public static func bitString(_ content: Data, unusedBits: UInt8 = 0) -> Data {
        element(Tag.bitString, Data([unusedBits]) + content)
    }

    public static func octetString(_ content: Data) -> Data { element(Tag.octetString, content) }

    public static var null: Data { Data([Tag.null, 0x00]) }

    public static func utf8String(_ text: String) -> Data { element(Tag.utf8String, Data(text.utf8)) }

    public static func printableString(_ text: String) -> Data { element(Tag.printableString, Data(text.utf8)) }

    /// OID in Punktschreibweise.
    public static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        precondition(parts.count >= 2, "ungültige OID \(dotted)")
        var content: [UInt8] = [UInt8(parts[0] * 40 + parts[1])]
        for part in parts.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(part & 0x7F)]
            var value = part >> 7
            while value > 0 {
                chunk.insert(UInt8(value & 0x7F) | 0x80, at: 0)
                value >>= 7
            }
            content.append(contentsOf: chunk)
        }
        return element(Tag.oid, Data(content))
    }

    /// Kontextspezifisches Element `[n]` (konstruiert oder einfach).
    public static func context(_ number: UInt8, constructed: Bool = true, _ content: Data) -> Data {
        element(0x80 | (constructed ? 0x20 : 0) | (number & 0x1F), content)
    }

    private static let utcFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return formatter
    }()

    private static let generalizedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return formatter
    }()

    private static let formatterLock = NSLock()

    /// UTCTime (bis 2049) bzw. GeneralizedTime (ab 2050), wie RFC 5280 verlangt.
    public static func time(_ date: Date) -> Data {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2000
        if year < 2050 {
            return element(Tag.utcTime, Data(utcFormatter.string(from: date).utf8))
        }
        return element(Tag.generalizedTime, Data(generalizedFormatter.string(from: date).utf8))
    }

    /// AlgorithmIdentifier `{ oid, NULL }`.
    public static func algorithm(_ oid: String) -> Data {
        sequence([DER.oid(oid), null])
    }

    // MARK: Lesen

    /// Ein gelesenes Element.
    public struct Node: Sendable, Equatable {
        public var tag: UInt8
        public var content: Data
        /// Gesamtes Element samt Tag und Länge (für Signaturprüfungen).
        public var encoded: Data

        public var isConstructed: Bool { tag & 0x20 != 0 }

        /// Kinder eines konstruierten Elements.
        public func children() throws -> [Node] {
            try DER.parseAll(content)
        }

        /// INTEGER als vorzeichenlose Bytes (ohne führende Null).
        public var unsignedInteger: Data {
            Data(content.drop { $0 == 0 })
        }

        /// INTEGER als Int (klein).
        public var intValue: Int? {
            guard tag == Tag.integer, !content.isEmpty, content.count <= 8 else { return nil }
            var value = Int(Int8(bitPattern: content[content.startIndex]))
            for byte in content.dropFirst() { value = value << 8 | Int(byte) }
            return value
        }

        /// Inhalt eines BIT STRING ohne das Byte der ungenutzten Bits.
        public var bitStringContent: Data? {
            guard tag == Tag.bitString, !content.isEmpty else { return nil }
            return Data(content.dropFirst())
        }

        /// OID in Punktschreibweise.
        public var oidString: String? {
            guard tag == Tag.oid, let first = content.first else { return nil }
            var parts = [String(first / 40), String(first % 40)]
            var value: UInt64 = 0
            for byte in content.dropFirst() {
                value = value << 7 | UInt64(byte & 0x7F)
                if byte & 0x80 == 0 {
                    parts.append(String(value))
                    value = 0
                }
            }
            return parts.joined(separator: ".")
        }

        /// Zeichenkette (UTF8String, PrintableString, IA5String …).
        public var stringValue: String? {
            switch tag {
            case Tag.utf8String, Tag.printableString, Tag.ia5String, 0x14, 0x1E:
                return String(decoding: content, as: UTF8.self)
            default:
                return nil
            }
        }

        /// UTCTime/GeneralizedTime (RFC 5280: UTCTime-Jahre ab 50 sind 19xx).
        public var dateValue: Date? {
            guard tag == Tag.utcTime || tag == Tag.generalizedTime else { return nil }
            let text = String(decoding: content, as: UTF8.self)
            guard text.hasSuffix("Z") else { return nil }
            let digits = Array(text.dropLast().prefix { $0.isNumber })
            func number(_ offset: Int, _ count: Int) -> Int? {
                guard offset + count <= digits.count else { return nil }
                return Int(String(digits[offset..<(offset + count)]))
            }
            var components = DateComponents()
            var offset = 0
            if tag == Tag.utcTime {
                guard let year = number(0, 2) else { return nil }
                components.year = year >= 50 ? 1900 + year : 2000 + year
                offset = 2
            } else {
                guard let year = number(0, 4) else { return nil }
                components.year = year
                offset = 4
            }
            guard let month = number(offset, 2), let day = number(offset + 2, 2),
                  let hour = number(offset + 4, 2), let minute = number(offset + 6, 2) else { return nil }
            components.month = month
            components.day = day
            components.hour = hour
            components.minute = minute
            components.second = number(offset + 8, 2) ?? 0
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return calendar.date(from: components)
        }
    }

    /// Liest genau ein Element (ohne Rest).
    public static func parse(_ data: Data) throws -> Node {
        let nodes = try parseAll(data)
        guard nodes.count == 1 else { throw CloudError.crypto("DER: erwartet genau ein Element") }
        return nodes[0]
    }

    /// Liest alle Elemente nacheinander.
    public static func parseAll(_ data: Data) throws -> [Node] {
        let bytes = [UInt8](data)
        var index = 0
        var nodes: [Node] = []
        while index < bytes.count {
            let start = index
            let tag = bytes[index]
            index += 1
            guard tag & 0x1F != 0x1F else { throw CloudError.crypto("DER: mehrteilige Tags werden nicht unterstützt") }
            guard index < bytes.count else { throw CloudError.crypto("DER: Länge fehlt") }
            var length = Int(bytes[index])
            index += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count > 0, count <= 4, index + count <= bytes.count else {
                    throw CloudError.crypto("DER: ungültige Länge")
                }
                length = 0
                for _ in 0..<count {
                    length = length << 8 | Int(bytes[index])
                    index += 1
                }
            }
            guard length >= 0, index + length <= bytes.count else { throw CloudError.crypto("DER: Element unvollständig") }
            let content = Data(bytes[index..<(index + length)])
            index += length
            nodes.append(Node(tag: tag, content: content, encoded: Data(bytes[start..<index])))
        }
        return nodes
    }
}

/// RSA-Schlüsselstrukturen (PKCS#1, SPKI, PKCS#8).
public enum RSAKeyEncoding {

    /// `RSAPublicKey ::= SEQUENCE { modulus, publicExponent }`.
    public static func pkcs1PublicKey(modulus: Data, exponent: Data) -> Data {
        DER.sequence([DER.integer(unsigned: modulus), DER.integer(unsigned: exponent)])
    }

    /// SubjectPublicKeyInfo aus einem PKCS#1-RSAPublicKey.
    public static func spki(fromPKCS1PublicKey pkcs1: Data) -> Data {
        DER.sequence([DER.algorithm(DER.OID.rsaEncryption), DER.bitString(pkcs1)])
    }

    /// PKCS#1-RSAPublicKey aus einer SubjectPublicKeyInfo.
    public static func pkcs1PublicKey(fromSPKI spki: Data) throws -> Data {
        let root = try DER.parse(spki)
        let parts = try root.children()
        guard parts.count == 2, let algorithm = try parts[0].children().first?.oidString,
              algorithm == DER.OID.rsaEncryption, let key = parts[1].bitStringContent else {
            throw CloudError.crypto("SPKI ist kein RSA-Schlüssel")
        }
        return key
    }

    /// Modulus und Exponent eines PKCS#1-RSAPublicKey.
    public static func publicComponents(ofPKCS1PublicKey pkcs1: Data) throws -> (modulus: Data, exponent: Data) {
        let parts = try DER.parse(pkcs1).children()
        guard parts.count == 2, parts[0].tag == DER.Tag.integer, parts[1].tag == DER.Tag.integer else {
            throw CloudError.crypto("ungültiger öffentlicher RSA-Schlüssel")
        }
        return (parts[0].unsignedInteger, parts[1].unsignedInteger)
    }

    /// SPKI aus einem privaten PKCS#1-Schlüssel (`RSAPrivateKey`: version, n, e, d, …).
    public static func spki(fromPKCS1PrivateKey pkcs1: Data) throws -> Data {
        let parts = try DER.parse(pkcs1).children()
        guard parts.count >= 9, parts[1].tag == DER.Tag.integer, parts[2].tag == DER.Tag.integer else {
            throw CloudError.crypto("ungültiger privater RSA-Schlüssel")
        }
        return spki(fromPKCS1PublicKey: pkcs1PublicKey(modulus: parts[1].unsignedInteger,
                                                       exponent: parts[2].unsignedInteger))
    }

    /// Schlüssellänge in Bits (aus dem Modulus).
    public static func modulusBits(ofSPKI spki: Data) throws -> Int {
        let modulus = try publicComponents(ofPKCS1PublicKey: pkcs1PublicKey(fromSPKI: spki)).modulus
        guard let first = modulus.first else { return 0 }
        return (modulus.count - 1) * 8 + (8 - first.leadingZeroBitCount)
    }

    /// PKCS#1-Schlüssel aus PKCS#8 `PrivateKeyInfo` (bzw. unverändert, wenn er schon PKCS#1 ist).
    public static func pkcs1PrivateKey(fromPKCS8 data: Data) throws -> Data {
        let parts = try DER.parse(data).children()
        if parts.count >= 9 { return data }  // bereits PKCS#1
        guard parts.count >= 3, parts[2].tag == DER.Tag.octetString,
              try parts[1].children().first?.oidString == DER.OID.rsaEncryption else {
            throw CloudError.crypto("PKCS#8-Schlüssel ist kein RSA-Schlüssel")
        }
        return parts[2].content
    }

    /// PEM-Text.
    public static func pem(_ der: Data, label: String) -> String {
        let base64 = der.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        return "-----BEGIN \(label)-----\n" + lines.joined(separator: "\n") + "\n-----END \(label)-----\n"
    }

    /// DER aus PEM (oder Base64 ohne Kopfzeilen).
    public static func der(fromPEM text: String) -> Data? {
        let body = text.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()
            .trimmingCharacters(in: .whitespaces)
        return Data(base64Encoded: body)
    }
}
