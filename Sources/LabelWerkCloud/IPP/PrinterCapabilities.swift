import Foundation
import LabelWerkKit

/// Eine LabelWerk-Warteschlange, die als Cloud-Drucker veröffentlicht wird.
public struct PublishedQueue: Sendable, Equatable {
    public var queueName: String
    /// Anzeigename (Beschreibung der Warteschlange).
    public var displayName: String
    /// `printer-make-and-model`, z. B. „Zebra ZD421t (LabelWerk)“.
    public var makeAndModel: String
    /// Etikettengröße der Warteschlange (fest je Cloud-Drucker).
    public var labelSize: QueueLabelSize
    public var dpi: Int
    /// CUPS-Zustand 3 (bereit), 4 (druckt), 5 (angehalten).
    public var printerState: Int32
    /// `printer-state-reasons` der Warteschlange (ohne `none`).
    public var stateReasons: [String]
    public var isAcceptingJobs: Bool

    public init(queueName: String, displayName: String, makeAndModel: String, labelSize: QueueLabelSize,
                dpi: Int = 203, printerState: Int32 = 3, stateReasons: [String] = [], isAcceptingJobs: Bool = true) {
        self.queueName = queueName
        self.displayName = displayName
        self.makeAndModel = makeAndModel
        self.labelSize = labelSize
        self.dpi = dpi
        self.printerState = printerState
        self.stateReasons = stateReasons
        self.isAcceptingJobs = isAcceptingJobs
    }
}

/// Fähigkeiten für Update-Output-Device-Attributes.
public enum PrinterCapabilities {

    /// Zahl für Mediennamen: höchstens zwei Nachkommastellen, ohne Nullen am Ende (`57`, `76.2`).
    static func number(_ value: Double) -> String {
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// PWG-Medienname `custom_lw-<w>x<h>mm_<w>x<h>mm`.
    public static func mediaName(for size: QueueLabelSize) -> String {
        let dims = "\(number(size.widthMM))x\(number(size.heightMM))mm"
        return "custom_lw-\(dims)_\(dims)"
    }

    /// `media-col` der Etikettengröße (Maße in 1/100 mm, Ränder 0).
    public static func mediaCol(for size: QueueLabelSize) -> IPPValue {
        .collection([
            IPPAttribute("media-size", .collection([
                IPPAttribute("x-dimension", .integer(Int32(size.widthHundredths))),
                IPPAttribute("y-dimension", .integer(Int32(size.heightHundredths))),
            ])),
            IPPAttribute("media-top-margin", .integer(0)),
            IPPAttribute("media-bottom-margin", .integer(0)),
            IPPAttribute("media-left-margin", .integer(0)),
            IPPAttribute("media-right-margin", .integer(0)),
            IPPAttribute("media-source", .keyword("main")),
        ])
    }

    /// Alle Attribute der Druckergruppe.
    ///
    /// - Parameter documentFormats: angebotene Formate (Standard nur PDF; URF nur, wenn konfiguriert).
    public static func capabilityAttributes(for queue: PublishedQueue,
                                            documentFormats: [String] = ["application/pdf"]) -> [IPPAttribute] {
        let formats = documentFormats.isEmpty ? ["application/pdf"] : documentFormats
        let media = mediaName(for: queue.labelSize)
        let dpi = Int32(queue.dpi > 0 ? queue.dpi : 203)
        let reasons = queue.stateReasons.isEmpty ? ["none"] : queue.stateReasons
        let state = [3, 4, 5].contains(queue.printerState) ? queue.printerState : 3
        return [
            IPPAttribute("printer-make-and-model", .text(queue.makeAndModel)),
            IPPAttribute("document-format-supported", formats.map { .mimeType($0) }),
            IPPAttribute("document-format-default", .mimeType(formats.contains("application/pdf") ? "application/pdf" : formats[0])),
            IPPAttribute("copies-supported", .range(1, 999)),
            IPPAttribute("copies-default", .integer(1)),
            IPPAttribute("sides-supported", .keyword("one-sided")),
            IPPAttribute("sides-default", .keyword("one-sided")),
            IPPAttribute("print-color-mode-supported", .keyword("monochrome")),
            IPPAttribute("print-color-mode-default", .keyword("monochrome")),
            IPPAttribute("printer-resolution-supported", .resolution(dpi, dpi, 3)),
            IPPAttribute("printer-resolution-default", .resolution(dpi, dpi, 3)),
            IPPAttribute("media-supported", .keyword(media)),
            IPPAttribute("media-default", .keyword(media)),
            IPPAttribute("media-ready", .keyword(media)),
            IPPAttribute("media-col-database", mediaCol(for: queue.labelSize)),
            IPPAttribute("media-col-default", mediaCol(for: queue.labelSize)),
            IPPAttribute("media-col-ready", mediaCol(for: queue.labelSize)),
            IPPAttribute("orientation-requested-supported", [.enumValue(3), .enumValue(4)]),
            IPPAttribute("orientation-requested-default", .enumValue(3)),
            IPPAttribute("printer-state", .enumValue(state)),
            IPPAttribute("printer-state-reasons", reasons.map { .keyword($0) }),
            IPPAttribute("printer-is-accepting-jobs", .boolean(queue.isAcceptingJobs)),
        ]
    }

    /// Prüfsumme der Attribute (erneut senden, wenn sie sich ändert).
    public static func fingerprint(_ attributes: [IPPAttribute]) -> String {
        var hasher = SHA256Hasher()
        let message = IPPMessage(code: 0, requestID: 0, groups: [IPPGroup(tag: .printer, attributes: attributes)])
        hasher.update(IPPCodec.encode(message))
        return hasher.hexDigest()
    }
}
