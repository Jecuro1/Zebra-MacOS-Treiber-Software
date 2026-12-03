import Foundation
import LabelWerkCore
import LabelWerkStatus
import LabelWerkTransport

// MARK: - Etikett einmessen

/// Warum ``PrinterClient/measureMedia(timing:)`` keine Etikettenlänge liefern konnte. Die Texte sind
/// deutsch und direkt für die Oberfläche gedacht (wie ``PrinterClientError``).
public enum MediaMeasurementError: Error, LocalizedError, Equatable, Sendable {
    /// Einmessen gibt es nur bei ZPL (`~JC`).
    case unsupportedLanguage(PrinterLanguage)
    /// Die Verbindung kann keine Antworten empfangen (z. B. CUPS-Warteschlange).
    case notBidirectional
    /// Der Drucker druckt gerade bzw. hat Formate im Puffer.
    case busy
    /// Der Drucker ist pausiert.
    case paused
    /// Der Druckkopf ist offen.
    case headOpen
    /// Keine Etiketten (Papier leer) – vor oder nach dem Einmessen.
    case paperOut
    /// Farbband leer (Thermotransfer).
    case ribbonOut
    /// Endlosmaterial: Es gibt keine Etikettenlänge zu messen.
    case continuousMedia
    /// Der Drucker antwortet nicht auf die Statusabfrage (`~HS`).
    case noResponse
    /// Der Drucker ist innerhalb der Frist nicht wieder bereit geworden.
    case timedOut
    /// Der Drucker hat nach dem Einmessen keine Etikettenlänge gemeldet.
    case noLength

    public var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let language):
            return "Etiketten lassen sich nur mit ZPL einmessen, nicht mit \(language.displayName)."
        case .notBidirectional:
            return "Einmessen ist über diese Verbindung nicht möglich, weil sie keine Antworten des Druckers empfangen kann."
        case .busy:
            return "Der Drucker druckt gerade."
        case .paused:
            return "Der Drucker ist pausiert."
        case .headOpen:
            return "Der Druckkopf ist offen."
        case .paperOut:
            return "Papier leer – der Drucker hat keine Etiketten gefunden."
        case .ribbonOut:
            return "Das Farbband ist leer."
        case .continuousMedia:
            return "Der Drucker ist auf Endlosmaterial eingestellt – es gibt keine Etikettenlänge zu messen."
        case .noResponse:
            return "Der Drucker antwortet nicht."
        case .timedOut:
            return "Der Drucker ist nach dem Einmessen nicht wieder bereit geworden."
        case .noLength:
            return "Der Drucker hat nach dem Einmessen keine Etikettenlänge gemeldet."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unsupportedLanguage, .notBidirectional:
            return "Verbinden Sie einen ZPL-Drucker direkt über Netzwerk, USB oder Bluetooth."
        case .busy:
            return "Warten Sie, bis der Auftrag gedruckt ist, und versuchen Sie es erneut."
        case .paused:
            return "Setzen Sie den Drucker fort (Pause-Taste) und versuchen Sie es erneut."
        case .headOpen:
            return "Schließen Sie den Druckkopf und versuchen Sie es erneut."
        case .paperOut:
            return "Legen Sie Etiketten ein, schließen Sie den Druckkopf und versuchen Sie es erneut."
        case .ribbonOut:
            return "Legen Sie ein neues Farbband ein und versuchen Sie es erneut."
        case .continuousMedia:
            return "Stellen Sie den Medientyp auf Etiketten mit Lücke bzw. Markierung um."
        case .noResponse, .timedOut:
            return "Prüfen Sie, ob der Drucker eingeschaltet und verbunden ist, und versuchen Sie es erneut."
        case .noLength:
            return "Messen Sie die Etikettenlänge mit dem Lineal und geben Sie sie von Hand ein."
        }
    }
}

/// Zeiten für ``PrinterClient/measureMedia(timing:)``.
///
/// `~JC` füllt weder Auftrags- noch Empfangspuffer – das Ende der Messung ist an `~HS` nicht direkt
/// ablesbar. Deshalb wird erst nach ``minimumWait`` ausgewertet und erst, wenn zwei aufeinanderfolgende
/// Antworten dieselbe Länge ohne Fehler und ohne Auftrag melden. Ist die Länge unverändert (das
/// Etikett hatte schon die eingestellte Länge), wird bis ``unchangedSettle`` weiter beobachtet, damit
/// späte Meldungen (Papier leer) erfasst werden. Dauert eine Kalibrierung länger als
/// ``unchangedSettle`` und ändert sie die Länge erst danach, gilt die alte Länge als gemessen – der
/// Standard (12 s) liegt deshalb deutlich über der üblichen Dauer (ZD421: etwa 3–6 s).
public struct MediaMeasurementTiming: Hashable, Sendable {
    /// Mindestwartezeit nach `~JC` (der Drucker schiebt mehrere Etiketten vor, je nach Gerät 5–15 s).
    public var minimumWait: Duration
    /// Abstand der Statusabfragen.
    public var pollInterval: Duration
    /// Bei unveränderter Länge frühestens nach dieser Zeit (ab `~JC`) fertig.
    public var unchangedSettle: Duration
    /// Gesamtfrist ab `~JC`.
    public var timeout: Duration
    /// Frist je Statusabfrage (`nil` = ``PrinterClient/Timeouts/response``).
    public var statusTimeout: Duration?

    public init(minimumWait: Duration = .seconds(6), pollInterval: Duration = .seconds(1),
                unchangedSettle: Duration = .seconds(12), timeout: Duration = .seconds(30),
                statusTimeout: Duration? = nil) {
        self.minimumWait = minimumWait
        self.pollInterval = pollInterval
        self.unchangedSettle = unchangedSettle
        self.timeout = timeout
        self.statusTimeout = statusTimeout
    }

    /// 6 s Mindestwartezeit, Abfrage jede Sekunde, 12 s bei unveränderter Länge, höchstens 30 s.
    public static let standard = MediaMeasurementTiming()
}

extension PrinterClient {

    /// Misst die Etikettenlänge (Medienkalibrierung `~JC`) und liefert die gemessene Größe.
    ///
    /// Der Treiber sendet `^PW`/`^LL` mit jedem Auftrag; ``readMediaSize()`` meldet danach nur die
    /// eingestellte Länge. Erst eine Kalibrierung misst das eingelegte Etikett und stellt die Länge
    /// des Druckers darauf ein. Ablauf:
    ///
    /// 1. `~HS`: Druckkopf offen, Pause, laufender Auftrag oder Endlosmaterial → Fehler, ohne zu senden.
    /// 2. `~JC` senden (der Drucker schiebt einige Etiketten vor).
    /// 3. `~HS` abfragen, bis der Drucker wieder bereit ist (siehe ``MediaMeasurementTiming``). Druckkopf
    ///    offen bricht sofort ab, Papier leer, Farbband leer oder Pause in zwei aufeinanderfolgenden
    ///    Antworten ebenfalls; einzelne fehlende Antworten während der Messung sind erlaubt.
    /// 4. Gemessene Länge lesen: SGD `zpl.label_length`, sonst `~HS` (``readMediaSize()``), mit
    ///    ``DetectedMedia/LengthSource/measured``.
    ///
    /// Die Breite lässt sich nicht messen – ``DetectedMedia/widthDots`` ist die eingestellte
    /// Druckbreite. Zwischen den Abfragen ist der Client frei (andere Statusabfragen sind möglich).
    ///
    /// - Throws: ``MediaMeasurementError`` (nicht ZPL, kein Rückkanal, Druckerzustand, Frist),
    ///   ``PrinterClientError`` bei Verbindungsfehlern vor bzw. nach der Messung, `CancellationError`.
    public func measureMedia(timing: MediaMeasurementTiming = .standard) async throws -> DetectedMedia {
        guard language == .zpl else { throw MediaMeasurementError.unsupportedLanguage(language) }
        guard supportsBidirectional else { throw MediaMeasurementError.notBidirectional }

        // 1. Vorabprüfung.
        guard let before = try await measurementStatus(timeout: timing.statusTimeout, tolerant: false) else {
            throw MediaMeasurementError.noResponse
        }
        if before.headOpen { throw MediaMeasurementError.headOpen }
        if before.isBusy { throw MediaMeasurementError.busy }
        if before.paused { throw MediaMeasurementError.paused }
        if before.ribbonOut && before.thermalTransferMode { throw MediaMeasurementError.ribbonOut }
        if before.mediaIsContinuous { throw MediaMeasurementError.continuousMedia }
        // „Papier leer“ vorab nicht abweisen: Nach dem Einlegen einer Rolle meldet der Drucker das oft
        // noch, bis er kalibriert hat.

        // 2. Einmessen.
        try await perform(.calibrate)
        let clock = ContinuousClock()
        let start = clock.now
        try await Task.sleep(for: timing.minimumWait)

        // 3. Warten, bis der Drucker wieder bereit ist.
        var previousLength: Int?
        var stableReads = 0
        var answered = false
        var faultStreak: (error: MediaMeasurementError, count: Int)?
        while true {
            try Task.checkCancellation()
            let status = try await measurementStatus(timeout: timing.statusTimeout, tolerant: true)
            let elapsed = clock.now - start
            if let status {
                answered = true
                if status.headOpen { throw MediaMeasurementError.headOpen }
                let fault: MediaMeasurementError? = status.paperOut ? .paperOut
                    : (status.ribbonOut && status.thermalTransferMode) ? .ribbonOut
                    : status.paused ? .paused
                    : nil
                if let fault {
                    let count = faultStreak?.error == fault ? (faultStreak?.count ?? 0) + 1 : 1
                    faultStreak = (fault, count)
                    if count >= 2 { throw fault }
                    stableReads = 0
                    previousLength = nil
                } else if status.isBusy || status.labelLengthDots <= 0 {
                    faultStreak = nil
                    stableReads = 0
                    previousLength = nil
                } else {
                    faultStreak = nil
                    stableReads = status.labelLengthDots == previousLength ? stableReads + 1 : 1
                    previousLength = status.labelLengthDots
                    let changed = status.labelLengthDots != before.labelLengthDots
                    if stableReads >= 2 && (changed || elapsed >= timing.unchangedSettle) { break }
                }
            } else {
                stableReads = 0
                previousLength = nil
            }
            if elapsed >= timing.timeout {
                if let faultStreak { throw faultStreak.error }
                throw answered ? MediaMeasurementError.timedOut : MediaMeasurementError.noResponse
            }
            try await Task.sleep(for: timing.pollInterval)
        }

        // 4. Gemessene Länge lesen.
        guard var media = try await guarded({ try await self.collectMediaSize() }) else {
            throw MediaMeasurementError.noLength
        }
        media.lengthSource = .measured
        return media
    }

    /// `~HS` während des Einmessens. `tolerant`: Verbindungsfehler gelten als fehlende Antwort (der
    /// Drucker kann während der Messung kurz nicht antworten); die nächste Abfrage verbindet neu.
    private func measurementStatus(timeout: Duration?, tolerant: Bool) async throws -> HostStatus? {
        do {
            return try await guarded {
                let data = try await self.exchange(ZPL.hostStatus().description, operation: "Statusabfrage (~HS)",
                                                   timeout: timeout, isComplete: ResponseFraming.hostStatusComplete)
                guard !data.isEmpty else { return nil }
                return try? HostStatusParser.parse(data)
            }
        } catch PrinterClientError.transport(_) where tolerant {
            return nil
        }
    }
}
