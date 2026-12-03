import Foundation

/// Fehler beim Lesen einer IPP-Nachricht.
public enum IPPCodecError: Error, Equatable, Sendable, CustomStringConvertible {
    case truncated
    case invalidLength(String)
    case tooLarge(String)
    case malformed(String)

    public var description: String {
        switch self {
        case .truncated: return "IPP-Nachricht ist unvollständig"
        case .invalidLength(let detail): return "IPP-Nachricht hat eine ungültige Länge (\(detail))"
        case .tooLarge(let detail): return "IPP-Nachricht ist zu groß (\(detail))"
        case .malformed(let detail): return "IPP-Nachricht ist fehlerhaft (\(detail))"
        }
    }
}

/// Binärformat von IPP nach RFC 8010.
///
/// * Zusätzliche Werte eines Attributs tragen einen leeren Namen.
/// * Sammlungen (`begCollection` … `endCollection`) mit `memberAttrName`, auch verschachtelt.
/// * Unbekannte Werttags bleiben als ``IPPValue/raw(tag:_:)`` erhalten.
/// * Dokumentdaten nach `end-of-attributes` landen in ``IPPMessage/data``.
public enum IPPCodec {
    /// Höchstgröße des Attributteils.
    public static let maximumAttributeBytes = 1 * 1024 * 1024
    /// Höchstgröße der Dokumentdaten.
    public static let maximumDataBytes = 100 * 1024 * 1024

    // MARK: Schreiben

    public static func encode(_ message: IPPMessage) -> Data {
        var out = Data()
        out.append(message.versionMajor)
        out.append(message.versionMinor)
        appendUInt16(message.code, to: &out)
        appendUInt32(message.requestID, to: &out)
        for group in message.groups {
            out.append(group.tag.rawValue)
            for attribute in group.attributes {
                encode(attribute, to: &out)
            }
        }
        out.append(IPPTag.end.rawValue)
        out.append(message.data)
        return out
    }

    static func encode(_ attribute: IPPAttribute, to out: inout Data) {
        // Ein Attribut ohne Werte ist in IPP nicht darstellbar: als „no-value“ schreiben.
        let values = attribute.values.isEmpty ? [IPPValue.outOfBand(IPPTag.noValue.rawValue)] : attribute.values
        for (index, value) in values.enumerated() {
            encodeValue(value, name: index == 0 ? attribute.name : "", to: &out)
        }
    }

    static func encodeValue(_ value: IPPValue, name: String, to out: inout Data) {
        out.append(value.tag)
        appendString(name, to: &out)
        switch value {
        case .integer(let number), .enumValue(let number):
            appendUInt16(4, to: &out)
            appendUInt32(UInt32(bitPattern: number), to: &out)
        case .boolean(let flag):
            appendUInt16(1, to: &out)
            out.append(flag ? 1 : 0)
        case .string(let text, _):
            appendString(text, to: &out)
        case .octets(let data), .raw(_, let data):
            appendUInt16(UInt16(min(data.count, Int(UInt16.max))), to: &out)
            out.append(data.prefix(Int(UInt16.max)))
        case .range(let lower, let upper):
            appendUInt16(8, to: &out)
            appendUInt32(UInt32(bitPattern: lower), to: &out)
            appendUInt32(UInt32(bitPattern: upper), to: &out)
        case .resolution(let cross, let feed, let units):
            appendUInt16(9, to: &out)
            appendUInt32(UInt32(bitPattern: cross), to: &out)
            appendUInt32(UInt32(bitPattern: feed), to: &out)
            out.append(units)
        case .outOfBand:
            appendUInt16(0, to: &out)
        case .collection(let members):
            appendUInt16(0, to: &out)
            for member in members {
                out.append(IPPTag.memberAttrName.rawValue)
                appendUInt16(0, to: &out)
                appendString(member.name, to: &out)
                let memberValues = member.values.isEmpty ? [IPPValue.outOfBand(IPPTag.noValue.rawValue)] : member.values
                for memberValue in memberValues {
                    encodeValue(memberValue, name: "", to: &out)
                }
            }
            out.append(IPPTag.endCollection.rawValue)
            appendUInt16(0, to: &out)
            appendUInt16(0, to: &out)
        }
    }

    private static func appendUInt16(_ value: UInt16, to out: inout Data) {
        out.append(UInt8(value >> 8))
        out.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to out: inout Data) {
        out.append(UInt8(value >> 24))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private static func appendString(_ text: String, to out: inout Data) {
        let bytes = Array(text.utf8.prefix(Int(UInt16.max)))
        appendUInt16(UInt16(bytes.count), to: &out)
        out.append(contentsOf: bytes)
    }

    // MARK: Lesen

    public static func decode(_ data: Data) throws -> IPPMessage {
        var reader = Reader(bytes: [UInt8](data))
        guard reader.remaining >= 8 else { throw IPPCodecError.truncated }
        let major = try reader.byte()
        let minor = try reader.byte()
        let code = try reader.uint16()
        let requestID = try reader.uint32()
        var groups: [IPPGroup] = []
        var current: IPPGroup?

        func finishGroup() {
            if let group = current { groups.append(group) }
            current = nil
        }

        while true {
            guard reader.position <= maximumAttributeBytes else {
                throw IPPCodecError.tooLarge("Attribute über \(maximumAttributeBytes) Bytes")
            }
            let tag = try reader.byte()
            if tag == IPPTag.end.rawValue {
                finishGroup()
                break
            }
            if tag < 0x10 {
                // Neue Gruppe (auch eine wiederholte Gruppe gleichen Typs, etwa je Auftrag).
                finishGroup()
                guard let groupTag = IPPTag(rawValue: tag) else {
                    throw IPPCodecError.malformed(String(format: "unbekannter Gruppentag 0x%02X", tag))
                }
                current = IPPGroup(tag: groupTag, attributes: [])
                continue
            }
            guard current != nil else {
                throw IPPCodecError.malformed("Attribut vor der ersten Gruppe")
            }
            let name = try reader.string()
            let value = try decodeValue(tag: tag, reader: &reader, depth: 0)
            if name.isEmpty {
                guard let last = current!.attributes.indices.last else {
                    throw IPPCodecError.malformed("zusätzlicher Wert ohne Attribut")
                }
                current!.attributes[last].values.append(value)
            } else {
                current!.attributes.append(IPPAttribute(name, [value]))
            }
        }
        let rest = reader.rest()
        guard rest.count <= maximumDataBytes else {
            throw IPPCodecError.tooLarge("Dokument über \(maximumDataBytes) Bytes")
        }
        return IPPMessage(versionMajor: major, versionMinor: minor, code: code, requestID: requestID,
                          groups: groups, data: Data(rest))
    }

    private static func decodeValue(tag: UInt8, reader: inout Reader, depth: Int) throws -> IPPValue {
        let length = Int(try reader.uint16())
        if tag == IPPTag.begCollection.rawValue {
            try reader.skip(length)
            return try decodeCollection(reader: &reader, depth: depth + 1)
        }
        let bytes = try reader.bytes(length)
        func fixed(_ expected: Int) throws {
            guard length == expected else {
                throw IPPCodecError.invalidLength(String(format: "Tag 0x%02X: %d statt %d Bytes", tag, length, expected))
            }
        }
        func int32(_ offset: Int) -> Int32 {
            Int32(bitPattern: UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
                  | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3]))
        }
        if tag >= 0x10 && tag <= 0x1F {
            return .outOfBand(tag)
        }
        guard let known = IPPTag(rawValue: tag) else {
            return .raw(tag: tag, Data(bytes))
        }
        switch known {
        case .integer:
            try fixed(4)
            return .integer(int32(0))
        case .enumValue:
            try fixed(4)
            return .enumValue(int32(0))
        case .boolean:
            try fixed(1)
            return .boolean(bytes[0] != 0)
        case .rangeOfInteger:
            try fixed(8)
            return .range(int32(0), int32(4))
        case .resolution:
            try fixed(9)
            return .resolution(int32(0), int32(4), bytes[8])
        case .octetString:
            return .octets(Data(bytes))
        case .endCollection:
            throw IPPCodecError.malformed("endCollection außerhalb einer Sammlung")
        default:
            if known.isString {
                return .string(String(decoding: bytes, as: UTF8.self), known)
            }
            return .raw(tag: tag, Data(bytes))
        }
    }

    private static func decodeCollection(reader: inout Reader, depth: Int) throws -> IPPValue {
        guard depth <= 16 else { throw IPPCodecError.malformed("Sammlungen zu tief verschachtelt") }
        var members: [IPPAttribute] = []
        while true {
            let tag = try reader.byte()
            let nameLength = Int(try reader.uint16())
            if tag == IPPTag.endCollection.rawValue {
                try reader.skip(nameLength)
                let valueLength = Int(try reader.uint16())
                try reader.skip(valueLength)
                return .collection(members)
            }
            guard tag >= 0x10 else {
                throw IPPCodecError.malformed("Gruppentag innerhalb einer Sammlung")
            }
            try reader.skip(nameLength)
            if tag == IPPTag.memberAttrName.rawValue {
                let valueLength = Int(try reader.uint16())
                let name = String(decoding: try reader.bytes(valueLength), as: UTF8.self)
                members.append(IPPAttribute(name, []))
                continue
            }
            guard !members.isEmpty else {
                throw IPPCodecError.malformed("Sammlungswert ohne memberAttrName")
            }
            let value = try decodeValue(tag: tag, reader: &reader, depth: depth)
            members[members.count - 1].values.append(value)
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        var remaining: Int { bytes.count - position }

        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw IPPCodecError.truncated }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func uint16() throws -> UInt16 {
            guard remaining >= 2 else { throw IPPCodecError.truncated }
            defer { position += 2 }
            return UInt16(bytes[position]) << 8 | UInt16(bytes[position + 1])
        }

        mutating func uint32() throws -> UInt32 {
            guard remaining >= 4 else { throw IPPCodecError.truncated }
            defer { position += 4 }
            return UInt32(bytes[position]) << 24 | UInt32(bytes[position + 1]) << 16
                | UInt32(bytes[position + 2]) << 8 | UInt32(bytes[position + 3])
        }

        mutating func bytes(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, remaining >= count else { throw IPPCodecError.truncated }
            defer { position += count }
            return bytes[position..<(position + count)]
        }

        mutating func skip(_ count: Int) throws {
            _ = try bytes(count)
        }

        mutating func string() throws -> String {
            let length = Int(try uint16())
            return String(decoding: try bytes(length), as: UTF8.self)
        }

        func rest() -> ArraySlice<UInt8> {
            bytes[position...]
        }
    }
}
