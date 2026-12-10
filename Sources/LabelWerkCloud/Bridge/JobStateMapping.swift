import Foundation

/// Zustand eines lokalen CUPS-Auftrags.
public struct LocalJobState: Sendable, Equatable {
    /// CUPS `job-state` (3 wartet … 9 abgeschlossen).
    public var cupsState: Int32
    /// `printer-state-reasons` der Warteschlange (bzw. `job-printer-state-reasons`).
    public var printerReasons: [String]

    public init(cupsState: Int32, printerReasons: [String] = []) {
        self.cupsState = cupsState
        self.printerReasons = printerReasons
    }
}

/// CUPS-Zustand → Universal-Print-Zustand (`output-device-job-state`).
public enum JobStateMapping {

    /// Gründe, die Universal Print als „angehalten“ zeigen soll (ohne `-error`/`-warning`/`-report`).
    public static let blockingReasons: [String] = [
        "media-empty", "media-needed", "media-jam", "marker-supply-empty", "cover-open", "door-open",
        "paused", "offline", "spool-area-full",
    ]

    /// Schlüsselwort ohne Schweregrad-Endung.
    static func base(_ reason: String) -> String {
        for suffix in ["-error", "-warning", "-report"] where reason.hasSuffix(suffix) {
            return String(reason.dropLast(suffix.count))
        }
        return reason
    }

    /// Bekannte blockierende Gründe der Warteschlange.
    public static func blocking(_ reasons: [String]) -> [String] {
        var result: [String] = []
        for reason in reasons.map(base) where blockingReasons.contains(reason) && !result.contains(reason) {
            result.append(reason)
        }
        return result
    }

    /// * 3/4 (wartet/gehalten) → 5 `job-queued`
    /// * 5 → 5 `job-printing`; wartet der Drucker auf Papier oder Farbband (blockierende Gründe der
    ///   Warteschlange, das LabelWerk-Backend setzt den Auftrag danach fort), → 6 mit diesen Gründen
    /// * 6 (angehalten) → 6 mit den Gründen der Warteschlange (sonst `printer-stopped`)
    /// * 7 → 7, 8 → 8, 9 → 9
    public static func map(_ local: LocalJobState) -> (state: IPPJobState, reasons: [String]) {
        let blocked = blocking(local.printerReasons)
        switch local.cupsState {
        case 3, 4:
            return (.processing, ["job-queued"])
        case 5:
            return blocked.isEmpty ? (.processing, ["job-printing"]) : (.processingStopped, blocked)
        case 6:
            return (.processingStopped, blocked.isEmpty ? ["printer-stopped"] : blocked)
        case 7:
            return (.canceled, ["job-canceled-at-device"])
        case 8:
            return (.aborted, ["aborted-by-system"])
        case 9:
            return (.completed, ["job-completed-successfully"])
        default:
            return (.processing, ["job-queued"])
        }
    }

    /// Deutscher Text für `output-device-job-state-message` und die App.
    public static func message(state: IPPJobState, reasons: [String]) -> String {
        switch state {
        case .completed: return "Gedruckt"
        case .canceled: return "Abgebrochen"
        case .aborted: return "Abgebrochen (Fehler)"
        case .processingStopped:
            if reasons.contains("media-empty") || reasons.contains("media-needed") { return "Wartet auf Papier" }
            if reasons.contains("marker-supply-empty") { return "Wartet auf Farbband" }
            if reasons.contains("cover-open") || reasons.contains("door-open") { return "Druckkopf offen" }
            if reasons.contains("media-jam") { return "Papierstau" }
            return "Angehalten"
        case .processing:
            return reasons.contains("job-printing") ? "Wird gedruckt" : "In der Warteschlange"
        case .pending, .pendingHeld:
            return "Wartet"
        }
    }
}
