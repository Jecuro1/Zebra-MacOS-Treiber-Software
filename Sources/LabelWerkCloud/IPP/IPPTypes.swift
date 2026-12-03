import Foundation

/// Begrenzer- und Werttags nach RFC 8010 §3.5.
public enum IPPTag: UInt8, Sendable, Equatable, CaseIterable {
    // Gruppen (delimiter tags)
    case operation = 0x01
    case job = 0x02
    case end = 0x03
    case printer = 0x04
    case unsupported = 0x05
    case subscription = 0x06
    case eventNotification = 0x07
    case document = 0x09
    // Außerband-Werte
    case unsupportedValue = 0x10
    case unknown = 0x12
    case noValue = 0x13
    // Ganzzahlen
    case integer = 0x21
    case boolean = 0x22
    case enumValue = 0x23
    // Bytefolgen
    case octetString = 0x30
    case dateTime = 0x31
    case resolution = 0x32
    case rangeOfInteger = 0x33
    case begCollection = 0x34
    case textWithLanguage = 0x35
    case nameWithLanguage = 0x36
    case endCollection = 0x37
    // Zeichenketten
    case textWithoutLanguage = 0x41
    case nameWithoutLanguage = 0x42
    case keyword = 0x44
    case uri = 0x45
    case uriScheme = 0x46
    case charset = 0x47
    case naturalLanguage = 0x48
    case mimeMediaType = 0x49
    case memberAttrName = 0x4A

    /// Gruppentag (0x00–0x0F)?
    public var isDelimiter: Bool { rawValue < 0x10 }

    /// Zeichenkettentag (Wert als UTF-8)?
    public var isString: Bool {
        switch self {
        case .textWithoutLanguage, .nameWithoutLanguage, .keyword, .uri, .uriScheme, .charset,
             .naturalLanguage, .mimeMediaType, .memberAttrName:
            return true
        default:
            return false
        }
    }
}

/// IPP-Operationen (RFC 8011, PWG 5100.18 INFRA, RFC 3995/3996).
public enum IPPOperation: UInt16, Sendable, Equatable {
    case printJob = 0x0002
    case cancelJob = 0x0008
    case getJobAttributes = 0x0009
    case getJobs = 0x000A
    case getPrinterAttributes = 0x000B
    case createPrinterSubscriptions = 0x0016
    case getNotifications = 0x001C
    case acknowledgeDocument = 0x003F
    case acknowledgeJob = 0x0041
    case fetchDocument = 0x0042
    case fetchJob = 0x0043
    case getOutputDeviceAttributes = 0x0044
    case updateActiveJobs = 0x0045
    case deregisterOutputDevice = 0x0046
    case updateDocumentStatus = 0x0047
    case updateJobStatus = 0x0048
    case updateOutputDeviceAttributes = 0x0049
}

/// IPP-Statuscodes (Auswahl).
public enum IPPStatus {
    public static let successfulOK: UInt16 = 0x0000
    public static let successfulOKIgnoredOrSubstituted: UInt16 = 0x0001
    public static let clientErrorBadRequest: UInt16 = 0x0400
    public static let clientErrorForbidden: UInt16 = 0x0401
    public static let clientErrorNotAuthenticated: UInt16 = 0x0402
    public static let clientErrorNotPossible: UInt16 = 0x0404
    public static let clientErrorNotFound: UInt16 = 0x0406
    public static let clientErrorNotFetchable: UInt16 = 0x0420
    public static let serverErrorInternal: UInt16 = 0x0500
    public static let serverErrorBusy: UInt16 = 0x0507

    /// Erfolgreich (0x0000–0x00FF)?
    public static func isSuccess(_ code: UInt16) -> Bool { code < 0x0100 }
}

/// Ein Attributwert.
public indirect enum IPPValue: Sendable, Equatable {
    case integer(Int32)
    case boolean(Bool)
    case enumValue(Int32)
    /// Zeichenkette mit ihrem Tag (keyword, uri, text, name …).
    case string(String, IPPTag)
    case octets(Data)
    case range(Int32, Int32)
    /// Auflösung: quer, längs, Einheit (3 = dpi, 4 = dpcm).
    case resolution(Int32, Int32, UInt8)
    case collection([IPPAttribute])
    /// Außerbandwert (`unsupported`, `unknown`, `no-value`).
    case outOfBand(UInt8)
    /// Unbekannter oder nicht weiter ausgewerteter Tag (z. B. dateTime, textWithLanguage):
    /// Rohbytes bleiben erhalten.
    case raw(tag: UInt8, Data)

    /// Werttag dieses Werts.
    public var tag: UInt8 {
        switch self {
        case .integer: return IPPTag.integer.rawValue
        case .boolean: return IPPTag.boolean.rawValue
        case .enumValue: return IPPTag.enumValue.rawValue
        case .string(_, let tag): return tag.rawValue
        case .octets: return IPPTag.octetString.rawValue
        case .range: return IPPTag.rangeOfInteger.rawValue
        case .resolution: return IPPTag.resolution.rawValue
        case .collection: return IPPTag.begCollection.rawValue
        case .outOfBand(let tag): return tag
        case .raw(let tag, _): return tag
        }
    }

    // Bequeme Konstruktoren
    public static func keyword(_ text: String) -> IPPValue { .string(text, .keyword) }
    public static func text(_ text: String) -> IPPValue { .string(text, .textWithoutLanguage) }
    public static func name(_ text: String) -> IPPValue { .string(text, .nameWithoutLanguage) }
    public static func uri(_ text: String) -> IPPValue { .string(text, .uri) }
    public static func charset(_ text: String) -> IPPValue { .string(text, .charset) }
    public static func language(_ text: String) -> IPPValue { .string(text, .naturalLanguage) }
    public static func mimeType(_ text: String) -> IPPValue { .string(text, .mimeMediaType) }

    /// Zeichenkette (jeder Zeichenkettentag) oder `nil`.
    public var stringValue: String? {
        if case .string(let text, _) = self { return text }
        return nil
    }

    /// Ganzzahl (integer oder enum) oder `nil`.
    public var intValue: Int? {
        switch self {
        case .integer(let value), .enumValue(let value): return Int(value)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .boolean(let value) = self { return value }
        return nil
    }

    public var collectionValue: [IPPAttribute]? {
        if case .collection(let members) = self { return members }
        return nil
    }
}

/// Ein Attribut mit einem oder mehreren Werten (`1setOf`).
public struct IPPAttribute: Sendable, Equatable {
    public var name: String
    public var values: [IPPValue]

    public init(_ name: String, _ values: [IPPValue]) {
        self.name = name
        self.values = values
    }

    public init(_ name: String, _ value: IPPValue) {
        self.init(name, [value])
    }

    public var value: IPPValue? { values.first }
}

/// Eine Attributgruppe.
public struct IPPGroup: Sendable, Equatable {
    public var tag: IPPTag
    public var attributes: [IPPAttribute]

    public init(tag: IPPTag, attributes: [IPPAttribute]) {
        self.tag = tag
        self.attributes = attributes
    }

    public subscript(name: String) -> IPPAttribute? {
        attributes.first { $0.name == name }
    }
}

/// Eine IPP-Nachricht (Anfrage oder Antwort).
public struct IPPMessage: Sendable, Equatable {
    public var versionMajor: UInt8
    public var versionMinor: UInt8
    /// Operation (Anfrage) bzw. Status (Antwort).
    public var code: UInt16
    public var requestID: UInt32
    public var groups: [IPPGroup]
    /// Dokumentdaten nach dem Ende der Attribute.
    public var data: Data

    public init(versionMajor: UInt8 = 2, versionMinor: UInt8 = 0, code: UInt16, requestID: UInt32,
                groups: [IPPGroup], data: Data = Data()) {
        self.versionMajor = versionMajor
        self.versionMinor = versionMinor
        self.code = code
        self.requestID = requestID
        self.groups = groups
        self.data = data
    }

    public init(operation: IPPOperation, requestID: UInt32, groups: [IPPGroup], data: Data = Data()) {
        self.init(code: operation.rawValue, requestID: requestID, groups: groups, data: data)
    }

    /// Erste Gruppe mit `tag`.
    public func group(_ tag: IPPTag) -> IPPGroup? {
        groups.first { $0.tag == tag }
    }

    /// Alle Gruppen mit `tag` (z. B. je Auftrag eine Job-Gruppe in Get-Jobs).
    public func groups(_ tag: IPPTag) -> [IPPGroup] {
        groups.filter { $0.tag == tag }
    }

    /// Attribut aus der ersten Gruppe mit `tag`.
    public func attribute(_ name: String, in tag: IPPTag) -> IPPAttribute? {
        group(tag)?[name]
    }

    public var operation: IPPOperation? { IPPOperation(rawValue: code) }
    public var isSuccess: Bool { IPPStatus.isSuccess(code) }

    /// `status-message` der Antwort.
    public var statusMessage: String? {
        attribute("status-message", in: .operation)?.value?.stringValue
    }
}
