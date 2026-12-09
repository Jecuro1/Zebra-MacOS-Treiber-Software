import Foundation
import LabelWerkCore
import LabelWerkStatus
import LabelWerkTransport

// MARK: - Optionen, Ereignisse, Ergebnis

/// Einstellungen für ``PacedJobSender``.
public struct PacedJobOptions: Sendable, Hashable {
    /// Abfrageabstand, solange gedruckt wird.
    public var pollInterval: Duration
    /// Abfrageabstand, solange der Drucker wegen eines Fehlers oder einer Pause wartet.
    public var waitPollInterval: Duration
    /// Wartezeit auf eine `~HS`-Antwort.
    public var statusTimeout: Duration
    /// Vorab `^XA^JZY^XZ` senden: Ein Etikett, das ein Fehler unterbricht, druckt der Drucker danach
    /// erneut.
    public var reprintInterruptedLabel: Bool
    /// „Danach zusätzlich nachdrucken“ (`PrintSettings.reprintAfterError`, 0…99, 0 = keins): Nach
    /// „Papier leer“ oder „Farbband leer“ (auch einem Medienfehler, der von selbst verschwindet, z. B. ein
    /// Klebestreifen) die letzten `n` Etiketten, die vor dem Fehler fertig waren, zusätzlich erneut
    /// drucken – oft sind sie am Rollenende unbrauchbar. Das unterbrochene Etikett gehört nicht dazu
    /// (das druckt der Drucker wegen `^JZY` selbst erneut). Standard der Bibliothek: 0; App und Backend
    /// übergeben die Einstellung (dort Standard 1).
    public var reprintAfterError: Int
    /// Pausiert der Drucker nach einem behobenen Fehler (Papier/Farbband leer, Kopf offen), wird er mit
    /// `~PS` fortgesetzt. Eine Pause ohne vorherigen Fehler (Pause-Taste) bleibt bestehen.
    public var resumeAfterRecovery: Bool
    /// Wiederverbindungsversuche nach einem Verbindungsabbruch (je Abbruch).
    public var maxReconnectAttempts: Int
    /// Wartezeit vor dem ersten Wiederverbindungsversuch; verdoppelt sich je Versuch bis 30 s.
    public var reconnectDelay: Duration
    /// Aufeinanderfolgende unbeantwortete `~HS`-Abfragen während des Auftrags, ab denen die Verbindung
    /// als unterbrochen gilt.
    public var maxSilentPolls: Int
    /// Vorauslauf: Das nächste Format geht hinaus, sobald das vorige zu drucken begonnen hat (höchstens
    /// eins druckt, eins wartet). So druckt der Drucker durch, statt nach jedem Format das Auftragsende
    /// zu sehen (Abreißmodus: Vorschub und Rückzug je Etikett). `false` = immer nur ein Format im
    /// Drucker (früheres Verhalten).
    public var lookahead: Bool
    /// Abfrageabstand, solange Formate im Drucker sind (höchstens ``pollInterval``): Das nächste Format
    /// muss ankommen, bevor das druckende fertig ist.
    public var lookaheadPollInterval: Duration
    /// Ein Format, das nie als druckend gesehen wurde, gilt erst als fertig, wenn zwei `~HS`-Antworten
    /// „Puffer leer, kein Rest“ in Folge mindestens so weit auseinanderliegen: Dazwischen kann der Drucker
    /// es noch vorbereiten (aus dem Puffer genommen, Rest noch nicht gemeldet). Wie `LWB_IDLE_CONFIRM_MS`
    /// im CUPS-Backend.
    public var idleConfirmInterval: Duration

    public init(pollInterval: Duration = .milliseconds(250), waitPollInterval: Duration = .seconds(2),
                statusTimeout: Duration = .seconds(3), reprintInterruptedLabel: Bool = true,
                reprintAfterError: Int = 0,
                resumeAfterRecovery: Bool = true, maxReconnectAttempts: Int = 6,
                reconnectDelay: Duration = .seconds(2), maxSilentPolls: Int = 5,
                lookahead: Bool = true, lookaheadPollInterval: Duration = .milliseconds(100),
                idleConfirmInterval: Duration = .milliseconds(200)) {
        self.pollInterval = pollInterval
        self.waitPollInterval = waitPollInterval
        self.statusTimeout = statusTimeout
        self.reprintInterruptedLabel = reprintInterruptedLabel
        self.reprintAfterError = min(max(0, reprintAfterError), 99)
        self.resumeAfterRecovery = resumeAfterRecovery
        self.maxReconnectAttempts = max(0, maxReconnectAttempts)
        self.reconnectDelay = reconnectDelay
        self.maxSilentPolls = max(1, maxSilentPolls)
        self.lookahead = lookahead
        self.lookaheadPollInterval = lookaheadPollInterval
        self.idleConfirmInterval = idleConfirmInterval
    }

    public static let standard = PacedJobOptions()
}

/// Warum ein Auftrag gerade nicht weitergedruckt wird.
public enum PacedJobWaitReason: String, Sendable, Hashable, Codable, CaseIterable {
    /// Etiketten (Papier) leer.
    case mediaOut
    /// Farbband leer (nur im Thermotransfer-Modus).
    case ribbonOut
    /// Druckkopf offen.
    case headOpen
    /// Drucker pausiert.
    case paused
    /// Spendemodus: Das gedruckte Etikett muss entnommen werden.
    case labelWaitingToBePeeled
    /// Druckkopf zu heiß – der Drucker kühlt ab.
    case headTemperature

    /// Kurzbezeichnung, z. B. „Papier leer“.
    public var title: String {
        switch self {
        case .mediaOut: return "Papier leer"
        case .ribbonOut: return "Farbband leer"
        case .headOpen: return "Druckkopf offen"
        case .paused: return "Drucker pausiert"
        case .labelWaitingToBePeeled: return "Etikett entnehmen"
        case .headTemperature: return "Druckkopf zu heiß"
        }
    }

    /// Vollständige Meldung samt Handlungsanweisung (Deutsch), z. B. für `INFO:` im CUPS-Backend und
    /// `lwctl`.
    public var message: String {
        switch self {
        case .mediaOut:
            return "Papier leer – neue Etikettenrolle einlegen. Der Druck geht danach automatisch weiter."
        case .ribbonOut:
            return "Farbband leer – neues Farbband einlegen. Der Druck geht danach automatisch weiter."
        case .headOpen:
            return "Druckkopf offen – Druckkopf schließen. Der Druck geht danach automatisch weiter."
        case .paused:
            return "Drucker pausiert – zum Fortsetzen die Pause-Taste am Drucker drücken."
        case .labelWaitingToBePeeled:
            return "Etikett entnehmen – der Druck geht danach automatisch weiter."
        case .headTemperature:
            return "Druckkopf zu heiß – der Drucker kühlt ab und druckt danach automatisch weiter."
        }
    }

    /// `true` für Fehler, nach denen der Drucker das unterbrochene Etikett erneut druckt (`^JZY`) und
    /// nach deren Behebung eine Pause automatisch aufgehoben wird.
    public var isFault: Bool {
        self == .mediaOut || self == .ribbonOut || self == .headOpen
    }

    /// `true` für Papier leer und Farbband leer: Nach dem Beheben werden zusätzlich die zuletzt fertigen
    /// Etiketten nachgedruckt (``PacedJobOptions/reprintAfterError``). Ein offener Druckkopf allein
    /// zählt nicht.
    public var triggersReprint: Bool {
        self == .mediaOut || self == .ribbonOut
    }

    /// Papier- bzw. Farbbandende in `status` – unabhängig davon, ob ein anderer Grund (z. B. ein offener
    /// Druckkopf beim Einlegen) als ``reason(for:)`` vorgeht. Wie das CUPS-Backend: Papier- oder
    /// Farbband-Merker gesetzt ⇒ Nachdruck, Kopf offen allein ⇒ keiner. `nil` = keins von beiden.
    public static func reprintFault(in status: HostStatus) -> PacedJobWaitReason? {
        if status.paperOut { return .mediaOut }
        if status.ribbonOut && status.thermalTransferMode { return .ribbonOut }
        return nil
    }

    /// Grund aus `~HS`, der den Druck aufhält (`nil` = nichts hält ihn auf). Reihenfolge: Kopf offen,
    /// Papier leer, Farbband leer (nur Thermotransfer), Pause, Übertemperatur. Ein Etikett, das im
    /// Spendemodus auf Entnahme wartet, zählt nur, solange noch Etiketten ausstehen.
    public static func reason(for status: HostStatus) -> PacedJobWaitReason? {
        if status.headOpen { return .headOpen }
        if status.paperOut { return .mediaOut }
        if status.ribbonOut && status.thermalTransferMode { return .ribbonOut }
        if status.paused { return .paused }
        if status.overTemperature { return .headTemperature }
        if status.labelWaitingToBePeeled && status.labelsRemainingInBatch > 0 { return .labelWaitingToBePeeled }
        return nil
    }
}

/// Ereignisse während eines Auftrags (``PacedJobSender/send(_:characters:cancelPrefixLength:delayMilliseconds:onEvent:)``).
public enum PacedJobEvent: Sendable, Hashable {
    /// Der Auftrag beginnt: `total` Etiketten; `paced == false` bei Versand in einem Stück.
    case started(total: Int, paced: Bool)
    /// Fertig gedruckte Etiketten.
    case progress(printed: Int, total: Int)
    /// Der Drucker hält an (Papier leer …); der Auftrag wartet.
    case waiting(PacedJobWaitReason, printed: Int, total: Int)
    /// Der Drucker druckt wieder.
    case resumed(printed: Int, total: Int)
    /// Nach einem behobenen Fehler wurde die Pause des Druckers mit `~PS` aufgehoben.
    case resumeSent
    /// Kein Etikett-für-Etikett-Versand möglich (Grund); der Auftrag geht in einem Stück.
    case unpaced(String)
    /// Verbindung unterbrochen; Wiederverbindungsversuch `attempt`.
    case connectionLost(attempt: Int, message: String)
    /// Wieder verbunden.
    case reconnected
    /// Ein Teil wird nach einem Verbindungsabbruch erneut gesendet (`labels` Etiketten).
    case resending(labels: Int)
    /// Nach einem Verbindungsabbruch lässt sich nicht prüfen, ob der Drucker neu gestartet wurde (er
    /// meldet den Neustart-Merker nicht): Nichts wird automatisch wiederholt; bis zu `labels`
    /// Etiketten fehlen möglicherweise.
    case uncertain(labels: Int)
    /// Papier oder Farbband leer: Nach dem Beheben werden diese zuletzt fertigen Etiketten (1-basiert,
    /// aufsteigend) zusätzlich nachgedruckt, sofern ``PacedJobReprintChoice`` nichts anderes wählt.
    /// `completed`: bis zum Fehler fertige Etiketten (alle davon sind wählbar); `cause`: ``PacedJobWaitReason/mediaOut``
    /// oder ``PacedJobWaitReason/ribbonOut`` (für „Nachdruck 1 von 2 (Farbbandende)“).
    case reprintSuggested(labels: [Int], completed: Int, cause: PacedJobWaitReason)
    /// Beim Papier-/Farbbandfehler blieb offen, ob bis zu `labels` weitere Etiketten schon fertig waren: Zwei
    /// Formate lagen im Drucker, und keine Antwort zeigte, welches druckte (``PacedFlightState/openPair(_:status:)``).
    /// Das folgende ``reprintSuggested(labels:completed:cause:)`` enthält dann nur die sicher zuletzt fertigen
    /// Etiketten (`completed` zählt nur sie) – bitte prüfen, ob eines fehlt (wie die WARNING „offen, ob …
    /// bitte prüfen“ des CUPS-Backends, `note_reprint`).
    case reprintUncertain(labels: Int, cause: PacedJobWaitReason)
    /// Nachdruck läuft: Etikett `index` von `total` (z. B. „Nachdruck 1 von 2 (Etikettenende)“).
    case reprinting(index: Int, total: Int)
    /// Nachdruck fertig (`labels` Etiketten); danach geht der Auftrag weiter.
    case reprinted(labels: Int)
    /// Abgebrochen (`~JA` gesendet).
    case cancelled(printed: Int, total: Int)
    /// Alle Etiketten gedruckt (bzw. bei Versand in einem Stück: übergeben).
    case finished(printed: Int, total: Int)
}

/// Ergebnis eines Auftrags.
public struct PacedJobResult: Sendable, Hashable {
    /// Gedruckte (bei Versand in einem Stück: übergebene) Etiketten.
    public var printed: Int
    public var total: Int
    /// Etikett für Etikett gesendet und überwacht.
    public var paced: Bool
    /// Etiketten, die nach einem nicht prüfbaren Verbindungsabbruch möglicherweise fehlen
    /// (``PacedJobEvent/uncertain(labels:)``).
    public var uncertain: Int
    /// Zusätzlich nachgedruckte Etiketten nach Papier-/Farbbandende (zählen nicht zu ``printed``).
    public var reprinted: Int

    public init(printed: Int, total: Int, paced: Bool, uncertain: Int = 0, reprinted: Int = 0) {
        self.printed = printed
        self.total = total
        self.paced = paced
        self.uncertain = uncertain
        self.reprinted = reprinted
    }
}

/// Auswahl der nachzudruckenden Etiketten für den laufenden Fehler (Papier/Farbband leer), z. B. aus
/// dem Hinweis der App mit Vorschaubildern. Ohne Auswahl gilt ``PacedJobOptions/reprintAfterError``
/// (die letzten `n`). Gelesen wird beim Beheben des Fehlers; danach gilt wieder der Standard.
public final class PacedJobReprintChoice: @unchecked Sendable {
    private let lock = NSLock()
    private var labels: [Int]?

    public init() {}

    /// Etiketten (1-basiert) für den laufenden Fehler; `[]` = keins nachdrucken, `nil` = Standard.
    public func select(_ labels: [Int]?) {
        lock.lock()
        self.labels = labels
        lock.unlock()
    }

    /// Aktuelle Auswahl (`nil` = Standard).
    public var selection: [Int]? {
        lock.lock()
        defer { lock.unlock() }
        return labels
    }

    /// Liest die Auswahl und setzt sie zurück.
    func take() -> [Int]? {
        lock.lock()
        defer { lock.unlock() }
        let value = labels
        labels = nil
        return value
    }
}

// MARK: - Sender

/// Sendet einen ZPL-Auftrag Etikett für Etikett wie ein „normaler“ Drucker: Der Auftrag bleibt
/// bestehen, bis jedes Etikett gedruckt ist – auch wenn zwischendurch Papier oder Farbband ausgehen
/// oder der Druckkopf geöffnet wird. Danach geht er genau dort weiter, wo er stand.
///
/// Ablauf (ARCHITECTURE.md §7b „Etikett für Etikett drucken“):
/// 1. `~HS` prüft, ob der Drucker antwortet. Ohne Antwort, ohne Rückkanal (CUPS-Warteschlange) oder
///    bei EPL/CPCL geht der Auftrag wie bisher in einem Stück (``PacedJobEvent/unpaced(_:)``).
/// 2. Kopf (``PacedJobPlan/prologue``) samt `^XA^JZY^XZ` senden – mit „Aufträge vor dem Drucken
///    abbrechen“ wie ``PrinterClient/sendJob(_:cancelPrefixLength:delayMilliseconds:)`` in zwei Teilen.
/// 3. Je druckendem Format mit Vorauslauf (``PacedJobOptions/lookahead``, wie das CUPS-Backend): Es
///    geht hinaus, sobald der Drucker leer und bereit ist oder das vorige Format zu drucken begonnen
///    hat und keins wartet (`formats in receive buffer` = 0, `labels remaining` > 0, kein Fehler, keine
///    Pause). Höchstens eins druckt, eins wartet (``PacedFlightState``) – so druckt der Drucker durch,
///    statt nach jedem Format das Auftragsende zu sehen (Abreißmodus: Vorschub und Rückzug je
///    Etikett). Fortschritt aus `labels remaining` (auch bei `^PQ` > 1); ein Format ist fertig, wenn
///    das nächste beginnt bzw. der Drucker leer ist.
/// 4. Papier/Farbband leer, Kopf offen, Pause: ``PacedJobEvent/waiting(_:printed:total:)``, alle 2 s
///    prüfen; danach ``PacedJobEvent/resumed(printed:total:)``. Das unterbrochene Etikett druckt der
///    Drucker wegen `^JZY` selbst erneut. Pausiert er nach dem Fehler, folgt `~PS`.
/// 5. Abbruch (Task-Abbruch): `~JA` leert den Drucker, dann `CancellationError`.
/// 6. Vor dem ersten Etikett (Drucker bereit) speichert `~DG` den Neustart-Merker `R:LWAPP.GRF`
///    (1 Byte im RAM, beim Aus- und Einschalten weg); `^HW` prüft einmal, ob der Drucker ihn meldet.
/// 7. Papier/Farbband leer (Merker im Status, ``PacedJobWaitReason/reprintFault(in:)`` – auch wenn
///    zugleich der Druckkopf offen ist) mit ``PacedJobOptions/reprintAfterError`` > 0: Beim ersten
///    solchen Status eines Fehlers (bis zum nächsten störungsfreien Status)
///    ``PacedJobEvent/reprintSuggested(labels:completed:cause:)`` mit den letzten `n` fertigen
///    Etiketten; beim Beheben gilt die Auswahl aus ``PacedJobReprintChoice`` bzw. der Vorschlag. Sobald
///    alle Etiketten bis zum Fehler fertig sind und der Drucker Platz hat (das unterbrochene Etikett
///    druckt er wegen `^JZY` selbst erneut, ein wartendes Format druckt davor), gehen diese Etiketten
///    in Auftragsreihenfolge als ihre druckenden Formate ohne Pause hinaus
///    (``PacedJobPlan/reprintSegments(forLabels:)``,
///    ``PacedJobEvent/reprinting(index:total:)``), danach der Rest des Auftrags – auch wenn der Sensor
///    das Papierende erst nach dem fertigen Format meldet. Nach dem letzten Format wartet der Sender
///    auf eine zweite störungsfreie Statusmeldung: Endet die Rolle genau mit dem letzten Etikett,
///    wartet er wie sonst auf das Einlegen und druckt dann nach. Nie nach einem Abbruch, nie für einen
///    offenen Druckkopf allein, je Fehler einmal.
/// 8. Verbindungsabbruch: neu verbinden (mit wachsendem Abstand). Meldet der Drucker danach Formate
///    oder Restetiketten, hat er seinen Puffer behalten: weiter warten. Ist er leer, entscheidet der
///    Merker (sobald der Drucker bereit ist): vorhanden → er hat inzwischen fertig gedruckt, nichts
///    wiederholen; fehlt → er wurde neu gestartet: Vom druckenden Format zählt, was zuletzt als
///    gedruckt gemeldet war; Kopf samt `^JZY`, dann dessen restliche Exemplare und das wartende Format
///    ganz erneut senden (auch ohne vorherigen Fehler) – mitten in einer Pause- bzw. Schnittgruppe
///    zuerst bis zur nächsten Grenze, dann der Rest (``PacedJobPlan/Segment/forResend(remaining:)``).
///    Meldet er den Merker nicht, wird nichts automatisch wiederholt
///    (``PacedJobEvent/uncertain(labels:)``). Ein nur teilweise gesendetes Format verwirft `~JX`, dann
///    geht es erneut hinaus; ein vollständig angekommenes nicht.
public struct PacedJobSender: Sendable {
    public let client: PrinterClient
    public var options: PacedJobOptions

    public init(client: PrinterClient, options: PacedJobOptions = .standard) {
        self.client = client
        self.options = options
    }

    /// Sendet `data` (fertig kodierter Auftrag, z. B. aus `JobEncoder`) und kehrt erst zurück, wenn
    /// alle Etiketten gedruckt sind.
    ///
    /// - Parameters:
    ///   - characters: Steuerzeichen des Auftrags (`PrintSettings.effectiveControlCharacters`);
    ///     `nil` = erkennen.
    ///   - cancelPrefixLength: Länge der `~JA`-Zeile am Anfang (`JobEncoder.cancelPrefixLength()`).
    ///   - delayMilliseconds: Wartezeit nach der `~JA`-Zeile (`cancelDelayMs`).
    ///   - onEvent: Fortschritt und Wartegründe (beliebiger Thread).
    /// - Throws: `CancellationError` nach einem Abbruch (`~JA` ist dann gesendet), Verbindungsfehler
    ///   nach erfolglosen Wiederverbindungsversuchen.
    ///   - reprintChoice: Auswahl der nachzudruckenden Etiketten während eines Fehlers (`nil` = immer
    ///     ``PacedJobOptions/reprintAfterError``).
    @discardableResult
    public func send(_ data: Data, characters: ControlCharacters? = nil, cancelPrefixLength: Int? = nil,
                     delayMilliseconds: Int = 0, reprintChoice: PacedJobReprintChoice? = nil,
                     onEvent: @escaping @Sendable (PacedJobEvent) -> Void = { _ in }) async throws -> PacedJobResult {
        let language = await client.language
        guard language == .zpl else {
            return try await sendWhole(data, total: 0, cancelPrefixLength: cancelPrefixLength,
                                       delayMilliseconds: delayMilliseconds,
                                       reason: "EPL und CPCL melden den Druckfortschritt nicht – der Auftrag wird in einem Stück gesendet.",
                                       onEvent: onEvent)
        }
        let plan = PacedJobPlan.split(data, characters: characters)
        guard client.supportsBidirectional else {
            return try await sendWhole(data, total: plan.totalLabels, cancelPrefixLength: cancelPrefixLength,
                                       delayMilliseconds: delayMilliseconds,
                                       reason: "Die Verbindung hat keinen Rückkanal – der Auftrag wird in einem Stück gesendet.",
                                       onEvent: onEvent)
        }
        guard !plan.segments.isEmpty else {
            return try await sendWhole(data, total: 0, cancelPrefixLength: cancelPrefixLength,
                                       delayMilliseconds: delayMilliseconds,
                                       reason: "Der Auftrag enthält keine Etiketten.", onEvent: onEvent)
        }
        let run = PacedJobRun(client: client, options: options, plan: plan, reprintChoice: reprintChoice,
                              onEvent: onEvent)
        if try await run.probe() == nil {
            return try await sendWhole(data, total: plan.totalLabels, cancelPrefixLength: cancelPrefixLength,
                                       delayMilliseconds: delayMilliseconds,
                                       reason: "Der Drucker beantwortet keine Statusabfrage (~HS) – der Auftrag wird in einem Stück gesendet.",
                                       onEvent: onEvent)
        }
        return try await run.execute(cancelPrefixLength: cancelPrefixLength, delayMilliseconds: delayMilliseconds)
    }

    /// Versand in einem Stück (wie bisher).
    private func sendWhole(_ data: Data, total: Int, cancelPrefixLength: Int?, delayMilliseconds: Int,
                           reason: String, onEvent: @Sendable (PacedJobEvent) -> Void) async throws -> PacedJobResult {
        onEvent(.unpaced(reason))
        onEvent(.started(total: total, paced: false))
        try await client.sendJob(data, cancelPrefixLength: cancelPrefixLength, delayMilliseconds: delayMilliseconds)
        onEvent(.finished(printed: total, total: total))
        return PacedJobResult(printed: total, total: total, paced: false)
    }
}

// MARK: - Vorauslauf

/// Ein Format im Drucker aus Sicht des Vorauslaufs – wie `lwb_flight_state` im CUPS-Backend
/// (`Driver/backend/lwb_core.c`, ARCHITECTURE.md §10 „Vorauslauf“). Höchstens ``lookahead`` Formate
/// sind zugleich im Drucker: eins druckt, eins wartet.
///
/// `~HS` meldet `formats in receive buffer` (empfangene, noch nicht begonnene Formate) und
/// `labels remaining in batch` (Rest der Menge, die gerade gedruckt wird). Ein Format verlässt den
/// Puffer, wenn es zu drucken beginnt. Ein gerade gesendetes Format ist evtl. noch nicht gezählt
/// (``fresh``; manche Drucker verbuchen es erst nach einer Weile); eines, das nie als druckend gesehen
/// wurde, gilt erst nach zwei „leer“-Antworten im Abstand von mindestens
/// ``PacedJobOptions/idleConfirmInterval`` als fertig (dazwischen kann der Drucker es vorbereiten). Ob von
/// zwei Formaten das ältere fertig ist, entscheidet nur ein direkter Beleg – sonst bleibt das Paar offen
/// (``openPair(_:status:)``): kein drittes Format, Nachdruck und Neustart rechnen mit beidem.
struct PacedFlightState: Sendable, Hashable {
    /// Höchstzahl der Formate im Drucker (eins druckt, eins wartet).
    static let lookahead = 2

    var quantity: Int
    /// Zuletzt gemeldete Restexemplare (gilt, sobald ``started``).
    var remaining: Int
    /// Hat zu drucken begonnen (nicht mehr im Puffer, Restexemplare gehören zu ihm).
    var started = false
    /// Wurde im Puffer gezählt.
    var queued = false
    /// Rest des älteren in der letzten Antwort, die dieses (hinter ihm) im Puffer zeigte (`queued_rest`).
    var queuedRest = 0
    /// Gerade gesendet, noch keine Antwort ausgewertet.
    var fresh = true
    /// Antworten in Folge „nicht im Puffer, kein Rest“, ohne dass es begonnen hat, und die erste davon.
    var idleSeen = 0
    var idleSince: ContinuousClock.Instant?
    /// Mit nicht druckenden Formaten davor gesendet (die selbst im Puffer zählen könnten): Eine Antwort mit
    /// Formaten im Puffer belegt dann nicht, dass der Drucker wartende Formate zählt.
    var withSettings = false
    /// Nach einem Verbindungsabbruch zeigte keine Antwort, dass es ankam (evtl. verloren).
    var unconfirmed = false

    init(quantity: Int) {
        self.quantity = max(1, quantity)
        self.remaining = self.quantity
    }

    /// Bereits gedruckte Exemplare.
    var printed: Int { started ? max(0, quantity - remaining) : 0 }

    /// Noch eine „leer“-Antwort für ein nicht begonnenes Format: fertig?
    private mutating func idleConfirmed(now: ContinuousClock.Instant, confirm: Duration) -> Bool {
        if idleSeen == 0 { idleSince = now }
        idleSeen += 1
        return idleSeen >= 2 && now - (idleSince ?? now) >= confirm
    }

    /// Wertet eine `~HS`-Antwort (zum Zeitpunkt `now`) aus; liefert die Zahl der vorn fertig gewordenen
    /// Formate (die der Aufrufer zählt und entfernt). Ohne Wissen über den Drucker (wie
    /// `lwb_flights_apply`).
    static func apply(_ flights: inout [PacedFlightState], status: HostStatus,
                      now: ContinuousClock.Instant = .now, idleConfirm: Duration = .milliseconds(200)) -> Int {
        var counted = false
        return apply(&flights, status: status, now: now, idleConfirm: idleConfirm, waitingCounted: &counted)
    }

    /// Wie ``apply(_:status:now:idleConfirm:)``; erkennt zusätzlich, was über den Drucker belegt ist
    /// (`lwb_flights_update`): `waitingCounted` = er zählt ein Format, das hinter einem druckenden wartet,
    /// unter „Formate im Puffer“ (wie das ZPL-Handbuch es beschreibt). Belegt ist das, wenn eine Antwort das
    /// jüngere im Puffer zeigt, während das ältere druckt (Puffer > 0, Rest > 0), und mit dem jüngeren kein
    /// nicht druckendes Format gesendet wurde, das selbst im Puffer zählen könnte (``withSettings``) – dann
    /// wird es gesetzt. Es dient nur dazu, den Vorauslauf nicht abzuschalten, entscheidet aber bewusst nicht den
    /// offenen Fall (Puffer leer, Rest > 0, das jüngere nie im Puffer gesehen, Rest ≤ dem des älteren): Ein
    /// Drucker, der ein gerade empfangenes Format erst nach einer Weile verbucht (länger als eine Abfrage),
    /// zeigt dasselbe, während das ältere noch druckt – und ein einzelner falscher Beleg wirkte sonst für den
    /// ganzen Auftrag (drittes Format im Drucker, falscher Nachdruck, beim Neustart fehlende Etiketten ohne
    /// Hinweis). Ohne direkten Beleg kostet eine verspätete Antwort höchstens einen Vorschub.
    static func apply(_ flights: inout [PacedFlightState], status: HostStatus, now: ContinuousClock.Instant,
                      idleConfirm: Duration, waitingCounted: inout Bool) -> Int {
        guard !flights.isEmpty else { return 0 }
        let inBuffer = status.formatsInReceiveBuffer
        let remaining = status.labelsRemainingInBatch
        var done = 0
        if flights.count == 1 || !flights[0].started {
            if flights[0].started {
                if remaining > 0 {
                    flights[0].remaining = min(remaining, flights[0].quantity)
                } else {
                    done = 1
                }
            } else if inBuffer > 0 {
                flights[0].queued = true          // wartet im Puffer
                flights[0].idleSeen = 0
            } else if remaining > 0 {
                flights[0].started = true
                flights[0].remaining = min(remaining, flights[0].quantity)
                flights[0].idleSeen = 0
            } else if flights[0].queued || !flights[0].fresh {
                // Nicht (mehr) im Puffer, kein Rest: fertig – oder in Vorbereitung. Erst eine weitere
                // solche Antwort, mindestens `idleConfirm` später, zählt es als fertig.
                if flights[0].idleConfirmed(now: now, confirm: idleConfirm) { done = 1 }
            }
            // sonst: gerade gesendet und evtl. noch nicht gezählt – die nächste Antwort entscheidet
        } else {
            if inBuffer > 0 {
                flights[1].queued = true          // das jüngere wartet
                flights[1].idleSeen = 0
                if remaining > 0 {
                    flights[0].remaining = min(remaining, flights[0].quantity)
                    flights[1].queuedRest = remaining
                    // Wartet, während das ältere druckt: Der Drucker zählt wartende Formate.
                    if !flights[1].withSettings { waitingCounted = true }
                } else {
                    done = 1
                }
            } else if remaining > 0 {
                // Das jüngere hat begonnen, das ältere ist fertig – nur auf direkten Beleg: Der Rest ist größer
                // als der zuletzt dem älteren zugerechnete (ein Rest wächst nie – ein größerer gehört einem neuen
                // Format, also dem jüngeren), oder das jüngere wurde im Puffer gesehen, hat ihn verlassen, und der
                // Rest ist seine volle Menge, mindestens der Rest des älteren, als es zuletzt wartete
                // (``queuedRest``) – so nicht bei einem Drucker, der ein wartendes Format an einer
                // Etikettengrenze des älteren schon vorbereitet (dessen Rest ist dann kleiner). Sonst offen lassen
                // (nichts Drittes senden): Das jüngere ist evtl. noch nicht verbucht bzw. schon vorbereitet, oder
                // die Antwort kam verspätet – auch der Beleg ``waitingCounted`` entscheidet das nicht.
                let shown = flights[1].queued && remaining == flights[1].quantity
                    && remaining >= flights[1].queuedRest
                if shown || remaining > flights[0].remaining {
                    done = 1
                    flights[1].started = true
                    flights[1].remaining = min(remaining, flights[1].quantity)
                    flights[1].idleSeen = 0
                } else {
                    // Offen: Druckt noch das ältere, ist das sein Rest; druckt schon das jüngere, ist das
                    // ältere fertig. Mit diesem Rest zählt das ältere also nie zu viele Etiketten als gedruckt,
                    // und ein späterer größerer Rest zeigt sicher den Beginn des jüngeren.
                    flights[0].remaining = min(remaining, flights[0].quantity)
                }
            } else {
                // Kein Rest: das ältere ist fertig; das jüngere entscheidet die nächste Antwort.
                done = 1
                if flights[1].queued || !flights[1].fresh {
                    flights[1].idleSeen = 0
                    _ = flights[1].idleConfirmed(now: now, confirm: idleConfirm)
                }
            }
        }
        for index in done..<flights.count { flights[index].fresh = false }
        return done
    }

    /// Bleibt der offene Fall (`lwb_flights_open_pair`): zwei Formate, das ältere begonnen, das jüngere nicht
    /// (``apply`` sah keinen direkten Beleg – es war evtl. im Puffer, aber ein Rest, der nicht seine volle Menge
    /// ist, kann auch noch dem älteren gehören), Puffer leer, 0 < Rest ≤ Menge des jüngeren – druckt noch das
    /// ältere (mit diesem Rest) oder schon das jüngere? Ein Drucker, der das jüngere (noch) nicht zählt bzw. schon
    /// vorbereitet, sieht genauso aus wie eine verspätete Antwort; beim Nachdruck und nach einem Neustart rechnet
    /// der Sender dann mit beidem (``certainReprint(low:high:setting:)``).
    static func openPair(_ flights: [PacedFlightState], status: HostStatus) -> Bool {
        flights.count >= 2 && flights[0].started && !flights[1].started
            && status.formatsInReceiveBuffer == 0 && status.labelsRemainingInBatch > 0
            && status.labelsRemainingInBatch <= flights[1].quantity
    }

    /// Nachdruck, wenn beim Fehler offen ist, ob `low` oder `high` Etiketten fertig waren (``openPair(_:status:)``):
    /// so viele der `setting` zuletzt fertigen gehören in beiden Fällen dazu – die letzten bis `low`. Nie
    /// eines, das in einem der Fälle nicht dazugehört (wie `lwb_reprint_certain`).
    static func certainReprint(low: Int, high: Int, setting: Int) -> Int {
        max(0, min(low, setting - (max(high, low) - low)))
    }

    /// Ist noch ein Format zu bestätigen (`lwb_flights_settling`): Puffer leer, kein Rest, aber ein Format im
    /// Drucker, das nie als druckend gesehen wurde? Bei einem Fehler steht der Drucker; weitere Abfragen
    /// bestätigen es nach ``PacedJobOptions/idleConfirmInterval``.
    static func settling(count: Int, status: HostStatus) -> Bool {
        count > 0 && status.formatsInReceiveBuffer == 0 && status.labelsRemainingInBatch == 0
    }

    /// Darf ein weiteres Format hinaus? Ohne Format im Drucker: wenn er leer ist; sonst, wenn das
    /// (einzige) Format druckt und nichts wartet. Fehler und Pausen prüft der Aufrufer.
    static func slot(_ flights: [PacedFlightState], status: HostStatus) -> Bool {
        if flights.isEmpty {
            return status.formatsInReceiveBuffer == 0 && status.labelsRemainingInBatch == 0
        }
        guard flights.count < lookahead else { return false }
        return flights[0].started && status.formatsInReceiveBuffer == 0 && status.labelsRemainingInBatch > 0
    }
}

// MARK: - Ablauf eines Auftrags

/// Zustand eines laufenden Auftrags (nur innerhalb eines Tasks benutzt).
private final class PacedJobRun {
    let client: PrinterClient
    let options: PacedJobOptions
    let plan: PacedJobPlan
    let onEvent: @Sendable (PacedJobEvent) -> Void
    let characters: ControlCharacters
    let reprintChoice: PacedJobReprintChoice?

    /// Ein gesendetes (bzw. gerade gesendetes) Format.
    private struct Flight {
        /// Wie gesendet (ggf. mit angepasster Menge).
        var segment: PacedJobPlan.Segment
        /// Nachdruck (zählt nicht zum Fortschritt des Auftrags).
        var reprint: Bool
        var state: PacedFlightState
        /// Vollständig gesendet.
        var written = false
        /// Gesendet, während ein anderes Format im Drucker war (für ``checkWaitingCounted(_:done:)``).
        var behind = false

        init(segment: PacedJobPlan.Segment, reprint: Bool) {
            self.segment = segment
            self.reprint = reprint
            self.state = PacedFlightState(quantity: segment.quantity)
        }
    }

    /// Wofür ``waitForSlot(_:)`` wartet.
    private enum WaitMode {
        /// Platz für das nächste Format (Vorauslauf).
        case next
        /// Alles gedruckt, Drucker leer.
        case drain
        /// Auftragsende: wie `drain`, mit Nachdruck zweimal „leer“.
        case final
    }

    /// Formate im Drucker, älteste zuerst (höchstens ``PacedFlightState/lookahead``).
    private var flights: [Flight] = []
    /// Vorauslauf für diesen Auftrag (``PacedJobOptions/lookahead``; aus, wenn der Drucker wartende Formate
    /// offenbar nicht im Puffer zählt – ``checkWaitingCounted(_:done:)``).
    private lazy var lookahead = options.lookahead
    /// Belegt: Der Drucker zählt ein Format, das hinter einem druckenden wartet, unter „Formate im Puffer“
    /// (``PacedFlightState/apply(_:status:now:idleConfirm:waitingCounted:)``; für den ganzen Auftrag). Dann
    /// wird der Vorauslauf nie abgeschaltet; ein offenes Paar entscheidet es nicht.
    private var waitingCounted = false
    /// Solange das nicht belegt ist: wartend gesendete Formate, die nie im Puffer gesehen wurden.
    private var unseenWaiting = 0
    /// So viele schalten den Vorauslauf ab (wie `UNSEEN_WAITING_LIMIT` im CUPS-Backend).
    static let unseenWaitingLimit = 2
    /// Etiketten von Formaten, die nur über „zweimal leer“ als fertig zählen (nie druckend gesehen), solange
    /// danach kein Format beginnen gesehen wurde – ein Neustart bis dahin: nicht prüfbar.
    private var unverified = 0
    /// Nach einem Neustart des Druckers erneut zu sendende Formate (vor allem anderen).
    private var resendQueue: [Flight] = []
    /// Vollständig gedruckte Etiketten des Auftrags (fertige Formate).
    private var completed = 0
    /// Zuletzt gemeldeter Fortschritt.
    private var reported = -1
    /// Aktueller Wartegrund (`nil` = druckt).
    private var waitingReason: PacedJobWaitReason?
    /// Seit dem letzten störungsfreien Status trat ein Fehler auf (Papier/Farbband leer, Kopf offen).
    private var faultSeen = false
    /// Letzter verstandener Status.
    private var lastStatus: HostStatus?

    /// Neustart-Merker dieses Senders (das CUPS-Backend nutzt `R:LWJOB.GRF`).
    static let markerPath = "R:LWAPP.GRF"
    /// Merker gespeichert (vor dem ersten Etikett).
    private var sessionArmed = false
    /// Der Drucker meldet den Merker per `^HW` (geprüft beim ersten Speichern).
    private var markerSupported = false
    /// Etiketten, deren Druck nach einem Verbindungsabbruch nicht prüfbar war.
    private var uncertain = 0
    /// Kopf (Prolog + `^JZY`) samt Aufteilung nach `~JA` – für einen Neustart des Druckers.
    private var head = Data()
    private var headSplit: Int?
    private var headDelay = 0

    /// Laufender Papier-/Farbbandfehler: bis dahin fertige Etiketten (`nil` = kein solcher Fehler).
    private var reprintEpisode: Int?
    /// Papier-/Farbbandfehler, dessen Stand noch nicht feststeht (ein Format ist noch zu bestätigen).
    private var deferredFault: PacedJobWaitReason?
    /// Seit dem Fehler ausgewertete Antworten, solange ``deferredFault`` wartet.
    private var deferredReplies = 0
    /// Vorgeschlagener Nachdruck des laufenden Fehlers (``PacedJobEvent/reprintSuggested(labels:completed:cause:)``).
    private var reprintDefault: [Int] = []
    /// Die zuletzt für die Formate im Drucker ausgewertete Antwort (nach einem Neustart: blieb offen, welches
    /// von zwei Formaten druckte? ``flightsToResend()``).
    private var appliedStatus: HostStatus?
    /// Nach dem behobenen Fehler nachzudruckende Etiketten (1-basiert).
    private var pendingReprint: [Int] = []
    /// Der Nachdruck beginnt erst, wenn so viele Etiketten des Auftrags fertig sind (Stand beim Fehler).
    private var reprintAnchor = 0
    /// Noch zu sendende Formate des laufenden Nachdrucks.
    private var reprintQueue: [PacedJobPlan.Segment] = []
    /// Ein Nachdruck läuft (bis sein letztes Format fertig ist).
    private var reprintRunOpen = false
    /// Etiketten des laufenden Nachdrucks bzw. davon fertige.
    private var reprintCount = 0
    private var reprintDone = 0
    /// Bisher nachgedruckte Etiketten.
    private var reprinted = 0
    /// Zuletzt gemeldetes Nachdruck-Etikett im laufenden Nachdruck.
    private var reprintReported = 0

    init(client: PrinterClient, options: PacedJobOptions, plan: PacedJobPlan,
         reprintChoice: PacedJobReprintChoice?, onEvent: @escaping @Sendable (PacedJobEvent) -> Void) {
        self.client = client
        self.options = options
        self.plan = plan
        self.reprintChoice = reprintChoice
        self.onEvent = onEvent
        self.characters = plan.characters
    }

    private var total: Int { plan.totalLabels }

    private var reprintEnabled: Bool { options.reprintAfterError > 0 || reprintChoice != nil }

    private func command(_ zpl: ZPLCommand) -> Data {
        Data(zpl.rendered(with: characters).utf8)
    }

    /// Erste Statusabfrage; `nil` = keine verständliche Antwort.
    func probe() async throws -> HostStatus? {
        let status = try await client.hostStatus(characters: characters, timeout: options.statusTimeout)
        lastStatus = status
        return status
    }

    func execute(cancelPrefixLength: Int?, delayMilliseconds: Int) async throws -> PacedJobResult {
        onEvent(.started(total: total, paced: true))
        do {
            var head = plan.prologue
            if options.reprintInterruptedLabel {
                head += command(ZPL.startFormat()) + command(ZPLCommand(.caret, "JZ", ["Y"])) + command(ZPL.endFormat())
                head += Data("\n".utf8)
            }
            let split = cancelPrefixLength.flatMap { $0 > 0 && $0 <= plan.prologue.count ? $0 : nil }
            self.head = head
            self.headSplit = split
            self.headDelay = delayMilliseconds
            try await withReconnect { [client] in
                try await client.sendJob(head, cancelPrefixLength: split, delayMilliseconds: delayMilliseconds)
            }
            report(0)
            for segment in plan.segments {
                // Downloads (Grafiken, Schriften) erst in einen leeren Drucker.
                try await readyForNext(lookahead && containsDownload(segment) ? .drain : .next)
                try await launch(Flight(segment: segment, reprint: false))
            }
            // Alles gedruckt; mit Nachdruck zweimal „leer“ (endet die Rolle mit dem letzten Etikett, meldet
            // mancher Drucker „Papier leer“ erst eine Abfrage später), Nachdrucke dazwischen.
            try await readyForNext(.final)
            if !plan.epilogue.isEmpty {
                let epilogue = plan.epilogue
                try await withReconnect { [client] in try await client.send(epilogue) }
            }
            if sessionArmed {
                await client.deleteVolatileMarker(Self.markerPath, characters: characters)
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                await cancelOnPrinter()
                onEvent(.cancelled(printed: min(total, max(reported, jobPrinted)), total: total))
                throw CancellationError()
            }
            throw error
        }
        onEvent(.finished(printed: total, total: total))
        return PacedJobResult(printed: total, total: total, paced: true, uncertain: uncertain, reprinted: reprinted)
    }

    /// Steht im Segment vor dem druckenden Format ein weiteres Format (`^XA^ST…^XZ` usw.)? Es könnte selbst
    /// unter „Formate im Puffer“ zählen. Im Zweifel ja (Bytes in Binärdaten zählen mit).
    private func containsOtherFormats(_ segment: PacedJobPlan.Segment) -> Bool {
        let bytes = [UInt8](segment.data)
        let prefix = characters.formatPrefix
        guard bytes.count >= 3 else { return false }
        var starts = 0
        for index in 0..<(bytes.count - 2) where bytes[index] == prefix
            && bytes[index + 1] & 0xDF == UInt8(ascii: "X") && bytes[index + 2] & 0xDF == UInt8(ascii: "A") {
            starts += 1
            if starts > 1 { return true }
        }
        return false
    }

    /// Enthält das Segment einen Download (`~DG`, `~DY`) vor seinem Format?
    private func containsDownload(_ segment: PacedJobPlan.Segment) -> Bool {
        let bytes = [UInt8](segment.data)
        let control = characters.controlPrefix
        guard bytes.count >= 3 else { return false }
        for index in 0..<(bytes.count - 2) where bytes[index] == control {
            let a = bytes[index + 1] & 0xDF, b = bytes[index + 2] & 0xDF
            if a == UInt8(ascii: "D") && (b == UInt8(ascii: "G") || b == UInt8(ascii: "Y")) { return true }
        }
        return false
    }

    // MARK: Fortschritt

    /// Gedruckte Etiketten des Auftrags: fertige Formate und die gedruckten Exemplare der Formate im
    /// Drucker.
    private var jobPrinted: Int {
        completed + flights.filter { !$0.reprint }.reduce(0) { $0 + $1.state.printed }
    }

    private func report(_ printed: Int) {
        let value = min(total, max(0, printed))
        guard value > reported else { return }
        reported = value
        onEvent(.progress(printed: value, total: total))
    }

    private func reportProgress() {
        if let first = flights.first, first.reprint {
            reportReprint(reprintDone + first.state.printed)
        }
        report(jobPrinted)
    }

    /// Meldet „Nachdruck k von n“ für das Etikett nach `finished` fertigen Nachdrucken (übersprungene
    /// Etiketten – zwischen zwei Abfragen gedruckt – mit).
    private func reportReprint(_ finished: Int) {
        guard reprintCount > 0 else { return }
        let index = min(reprintCount, max(1, finished + 1))
        while reprintReported < index {
            reprintReported += 1
            onEvent(.reprinting(index: reprintReported, total: reprintCount))
        }
    }

    // MARK: Formate im Drucker

    /// Wertet `status` für die Formate im Drucker aus und zählt fertige.
    private func applyStatus(_ status: HostStatus) {
        var states = flights.map(\.state)
        let done = PacedFlightState.apply(&states, status: status, now: .now, idleConfirm: options.idleConfirmInterval,
                                          waitingCounted: &waitingCounted)
        appliedStatus = status
        if lookahead { checkWaitingCounted(states, done: done) }
        for index in states.indices {
            flights[index].state = states[index]
            if states[index].started {
                unverified = 0                       // begonnen: alle früheren sind gedruckt
            } else if index < done {
                unverified += states[index].quantity
            }
        }
        for _ in 0..<done { completeFirst() }
    }

    /// Vorauslauf setzt voraus, dass der Drucker ein wartendes Format unter „formats in receive buffer“
    /// zählt, bis es zu drucken beginnt. Belegt ist das, sobald eine Antwort ein wartendes Format im Puffer
    /// zeigt, während ein anderes druckt (``waitingCounted``) – dann nie abschalten. Bis dahin ist ein
    /// Format, das hinter einem anderen gesendet wurde und begonnen bzw. fertig war, ohne je im Puffer
    /// gesehen worden zu sein, nur ein Hinweis (eine verspätete Antwort sieht genauso aus). Erst beim
    /// zweiten (``unseenWaitingLimit``) zählt dieser Drucker wartende Formate offenbar nicht – dann für den
    /// Rest des Auftrags immer nur ein Format im Drucker (wie das CUPS-Backend).
    private func checkWaitingCounted(_ states: [PacedFlightState], done: Int) {
        for index in states.indices where flights[index].behind && !states[index].queued
            && (index < done || states[index].started) {
            flights[index].behind = false           // je Format einmal
            guard !waitingCounted else { continue }
            unseenWaiting += 1
            if unseenWaiting >= Self.unseenWaitingLimit {
                lookahead = false
                return
            }
        }
    }

    /// Das älteste Format ist fertig gedruckt: zählen und entfernen.
    private func completeFirst() {
        let flight = flights.removeFirst()
        let quantity = flight.state.quantity
        if flight.reprint {
            reprintDone += quantity
            reprinted += quantity
            reportReprint(reprintDone)
            closeReprintRunIfDone()
        } else {
            completed += quantity
        }
        // Auch ein Format, das zwischen zwei Abfragen ganz gedruckt wurde, erscheint im Fortschritt.
        reportProgress()
    }

    /// Sendet `flight` als jüngstes Format (der Aufrufer hat Platz festgestellt); vorher beim ersten Mal
    /// den Neustart-Merker.
    private func launch(_ flight: Flight) async throws {
        try await armIfNeeded()
        var flight = flight
        flight.state = PacedFlightState(quantity: flight.segment.quantity)
        flight.state.withSettings = containsOtherFormats(flight.segment)
        flight.written = false
        flight.behind = !flights.isEmpty
        flights.append(flight)
        reportProgress()
        while true {
            do {
                try await client.send(flight.segment.data)
                flights[flights.count - 1].written = true
                flights[flights.count - 1].state.fresh = true
                return
            } catch where Self.isConnectionError(error) {
                // Wiederherstellen sendet ein nicht (vollständig) angekommenes Format selbst erneut bzw.
                // merkt es nach einem Neustart zum erneuten Senden vor.
                try await recover(after: error)
                return
            }
        }
    }

    /// Wartet auf einen Platz im Drucker und sendet davor, was Vorrang hat: nach einem Neustart erneut
    /// zu sendende Formate, dann vorgemerkte Nachdrucke (je Format wieder mit Vorauslauf).
    private func readyForNext(_ mode: WaitMode) async throws {
        while true {
            try await waitForSlot(mode)
            if !resendQueue.isEmpty {
                try await launch(resendQueue.removeFirst())
                continue
            }
            if !reprintQueue.isEmpty || reprintCanStart {
                try await reprintStep()
                continue
            }
            return
        }
    }

    /// Muss vor dem nächsten Format des Auftrags etwas anderes hinaus (Wiederholung, Nachdruck)?
    private var priorityWork: Bool {
        !resendQueue.isEmpty || !reprintQueue.isEmpty || reprintCanStart
    }

    /// Fragt `~HS` ab, zählt fertige Formate, meldet Fortschritt und Wartegründe und wartet, bis ein
    /// Format hinaus darf (kein Fehler, keine Pause – auch keine gewollte nach `^PQq,p,0,N`) bzw. – ohne
    /// etwas zu senden – bis der Drucker leer ist.
    private func waitForSlot(_ mode: WaitMode) async throws {
        var idleStreak = 0
        var silent = 0
        while true {
            try Task.checkCancellation()
            let answer: HostStatus?
            do {
                answer = try await client.hostStatus(characters: characters, timeout: options.statusTimeout)
            } catch where Self.isConnectionError(error) {
                try await recover(after: error)
                idleStreak = 0
                continue
            }
            guard let status = answer else {
                silent += 1
                if silent >= options.maxSilentPolls {
                    silent = 0
                    idleStreak = 0
                    try await recover(after: PrinterClientError.noResponse("Statusabfrage (~HS)"))
                } else {
                    try await Task.sleep(for: options.pollInterval)
                }
                continue
            }
            silent = 0
            lastStatus = status
            applyStatus(status)
            let blocked = try await handleReasons(status)
            reportProgress()
            let busy = status.formatsInReceiveBuffer > 0 || status.labelsRemainingInBatch > 0
                || status.partialFormatInProgress
            let idle = blocked == nil && flights.isEmpty && !busy
            idleStreak = idle ? idleStreak + 1 : 0
            if mode == .next || priorityWork {
                // Ein Nachdruck ist vorgemerkt, kann aber noch nicht beginnen: kein weiteres Format des
                // Auftrags davor (was beim Fehler nicht im Drucker war, druckt nach dem Nachdruck).
                let hold = !priorityWork && !pendingReprint.isEmpty
                if !hold, blocked == nil, lookahead || flights.isEmpty, !status.partialFormatInProgress,
                   PacedFlightState.slot(flights.map(\.state), status: status) {
                    return
                }
            } else {
                let needed = mode == .final && reprintEnabled ? 2 : 1
                if idle && idleStreak >= needed { return }
            }
            let delay = blocked ?? (flights.isEmpty ? options.pollInterval
                                                    : min(options.pollInterval, options.lookaheadPollInterval))
            try await Task.sleep(for: delay)
        }
    }

    /// Wartegründe aus `status`: Nachdruck vorschlagen, Ereignisse melden, nach einem behobenen Fehler
    /// `~PS`. Liefert die Wartezeit bis zur nächsten Abfrage, solange etwas den Druck aufhält (`nil` =
    /// nichts hält ihn auf).
    private func handleReasons(_ status: HostStatus) async throws -> Duration? {
        if let fault = PacedJobWaitReason.reprintFault(in: status) {
            // Aus den Merkern, nicht aus dem vorrangigen Grund: Kopf offen und Papier leer zugleich
            // (Rolle wird gerade gewechselt) löst den Nachdruck ebenfalls aus.
            // Der Stand steht fest, wenn kein Format mehr zu bestätigen ist und ein offenes Paar
            // (``PacedFlightState/openPair(_:status:)``) eine weitere Antwort des stehenden Druckers gesehen hat
            // (war das jüngere gerade erst gesendet, zählt er es evtl. erst dann – wartet es, im Puffer).
            let settling = PacedFlightState.settling(count: flights.count, status: status)
                || (PacedFlightState.openPair(flights.map(\.state), status: status) && deferredReplies == 0)
            noteFault(fault, status: status, settled: !settling)
        } else if let fault = deferredFault {
            // Der Fehler ist weg, bevor der Stand feststand: mit dem, was jetzt bekannt ist.
            noteFault(fault, status: status, settled: true)
        }
        if let reason = PacedJobWaitReason.reason(for: status) {
            if reason.isFault { faultSeen = true }
            if reason == .paused, faultSeen, options.resumeAfterRecovery {
                // Fehler behoben, der Drucker steht aber noch pausiert: fortsetzen.
                faultSeen = false
                try await client.send(command(ZPL.resume()))
                onEvent(.resumeSent)
                return options.pollInterval
            }
            if waitingReason != reason {
                waitingReason = reason
                onEvent(.waiting(reason, printed: min(total, max(reported, jobPrinted)), total: total))
            }
            return reason == .labelWaitingToBePeeled ? options.pollInterval : options.waitPollInterval
        }
        faultSeen = false
        faultCleared()
        if waitingReason != nil {
            waitingReason = nil
            onEvent(.resumed(printed: min(total, max(reported, jobPrinted)), total: total))
        }
        return nil
    }

    // MARK: Nachdruck nach Papier-/Farbbandende

    /// Kann der vorgemerkte Nachdruck beginnen? Erst, wenn alle Etiketten bis zum Fehler fertig sind
    /// (ein wartendes Format druckt davor) und kein anderer Nachdruck mehr läuft.
    private var reprintCanStart: Bool {
        reprintQueue.isEmpty && !reprintRunOpen && !pendingReprint.isEmpty && completed >= reprintAnchor
            && !flights.contains { $0.reprint }
    }

    /// Nächster Schritt eines Nachdrucks (ein Platz im Drucker ist frei): die gewählten Etiketten in
    /// Auftragsreihenfolge als ihre Formate (``PacedJobPlan/reprintSegments(forLabels:)``) vormerken
    /// bzw. das nächste davon senden.
    private func reprintStep() async throws {
        if reprintQueue.isEmpty {
            let labels = pendingReprint
            pendingReprint = []
            let segments = plan.reprintSegments(forLabels: labels)
            let count = segments.reduce(0) { $0 + $1.quantity }
            guard count > 0 else { return }
            reprintQueue = segments
            reprintCount = count
            reprintDone = 0
            reprintReported = 0
            reprintRunOpen = true
        }
        try await launch(Flight(segment: reprintQueue.removeFirst(), reprint: true))
    }

    /// Nach einem fertigen Nachdruck-Format: Ist der ganze Nachdruck gedruckt, ``PacedJobEvent/reprinted(labels:)``.
    private func closeReprintRunIfDone() {
        guard reprintRunOpen, reprintQueue.isEmpty, !flights.contains(where: \.reprint),
              !resendQueue.contains(where: \.reprint) else { return }
        reprintRunOpen = false
        onEvent(.reprinted(labels: reprintCount))
    }

    /// Ein Status mit Papier-/Farbbandende (``PacedJobWaitReason/reprintFault(in:)``): Beginnt damit ein
    /// solcher Fehler, den Nachdruck vorschlagen – sobald der Stand feststeht (`settled`: kein Format mehr
    /// zu bestätigen; der Drucker steht, weitere Abfragen bestätigen es nach
    /// ``PacedJobOptions/idleConfirmInterval``, etwa wenn die Rolle genau nach einem nie im Puffer gesehenen
    /// Format endete). Bleibt offen, welches von zwei Formaten druckte, nur die Etiketten vorschlagen, die in
    /// beiden Fällen zu den letzten gehören – nie ein falsches – und ``PacedJobEvent/reprintUncertain(labels:cause:)``
    /// melden (wie die WARNING von `note_reprint` im CUPS-Backend).
    private func noteFault(_ reason: PacedJobWaitReason, status: HostStatus, settled: Bool) {
        guard reason.triggersReprint, reprintEpisode == nil else { return }
        guard reprintEnabled else { return }
        guard settled else {
            deferredFault = reason
            deferredReplies += 1
            return
        }
        deferredFault = nil
        deferredReplies = 0
        let (low, high) = faultPrinted(status)
        let done = min(total, low)
        let count = PacedFlightState.certainReprint(low: low, high: high, setting: options.reprintAfterError)
        if high > low {
            // Offen, ob bis zu high − low weitere schon fertig waren: nur die sicheren vorschlagen, bitte prüfen.
            onEvent(.reprintUncertain(labels: high - low, cause: reason))
        }
        reprintEpisode = done
        reprintDefault = PacedJobPlan.lastLabels(count, of: done)
        reprintChoice?.select(nil)
        onEvent(.reprintSuggested(labels: reprintDefault, completed: done, cause: reason))
    }

    /// Fertige Etiketten des Auftrags beim Fehler (``jobPrinted``): `low` = `high`, außer es bleibt offen, ob
    /// noch das ältere von zwei Formaten druckt (mit dem gemeldeten Rest, `low`) oder schon das jüngere (das
    /// ältere fertig, der Rest gehört dem jüngeren, `high`) – ``PacedFlightState/openPair(_:status:)``.
    private func faultPrinted(_ status: HostStatus) -> (low: Int, high: Int) {
        let printed = jobPrinted
        let states = flights.map(\.state)
        guard PacedFlightState.openPair(states, status: status) else { return (printed, printed) }
        let rest = status.labelsRemainingInBatch
        let base = printed - (flights[0].reprint ? 0 : states[0].printed)
        let low = base + (flights[0].reprint ? 0 : states[0].quantity - min(rest, states[0].quantity))
        let high = base + (flights[0].reprint ? 0 : states[0].quantity)
            + (flights[1].reprint ? 0 : states[1].quantity - rest)
        return (low, high)
    }

    /// Störungsfreier Status: Ein Papier-/Farbbandfehler ist behoben – Auswahl übernehmen.
    private func faultCleared() {
        guard let done = reprintEpisode else { return }
        reprintEpisode = nil
        let chosen = reprintChoice?.take() ?? reprintDefault
        let valid = chosen.filter { (1...max(1, done)).contains($0) && done > 0 }
        guard !valid.isEmpty else { return }
        pendingReprint = Array(Set(pendingReprint + valid)).sorted()
        reprintAnchor = max(reprintAnchor, done)
    }

    // MARK: Neustart-Merker

    private enum RestartVerdict {
        /// Der Drucker hat seinen Puffer behalten.
        case kept
        /// Der Drucker wurde neu gestartet (Puffer und Einstellungen weg).
        case restarted
        /// Nicht prüfbar (der Drucker meldet den Merker nicht).
        case unknown
    }

    /// Vor dem ersten Etikett (der Drucker ist bereit): Merker speichern und einmal prüfen, ob der
    /// Drucker ihn per `^HW` meldet.
    private func armIfNeeded() async throws {
        guard !sessionArmed else { return }
        while true {
            do {
                try await client.storeVolatileMarker(Self.markerPath, characters: characters)
                let listed = try await client.volatileMarkerExists(Self.markerPath, characters: characters,
                                                                   timeout: options.statusTimeout)
                markerSupported = listed == true
                sessionArmed = true
                return
            } catch where Self.isConnectionError(error) {
                try await reconnect(after: error)
            }
        }
    }

    /// Nach dem Wiederverbinden: neu gestartet? Daten im Puffer bzw. ein Teilformat → behalten; sonst
    /// der Merker. `^HW` bearbeitet der Drucker erst, wenn er bereit ist – Fehler und Pausen werden dafür
    /// abgewartet (mit Wartegründen wie sonst). Verbindungsfehler gehen an den Aufrufer.
    private func restartVerdict(first: HostStatus, hadPartial: Bool) async throws -> RestartVerdict {
        if hadPartial { return .kept }
        var status = first
        var silent = 0
        while true {
            if status.formatsInReceiveBuffer > 0 || status.labelsRemainingInBatch > 0 { return .kept }
            guard markerSupported else { return .unknown }
            if let delay = try await handleReasons(status) {
                try await Task.sleep(for: delay)
            } else {
                guard let listed = try await client.volatileMarkerExists(Self.markerPath, characters: characters,
                                                                         timeout: options.statusTimeout) else {
                    return .unknown
                }
                return listed ? .kept : .restarted
            }
            while true {
                try Task.checkCancellation()
                if let answer = try await client.hostStatus(characters: characters, timeout: options.statusTimeout) {
                    status = answer
                    lastStatus = answer
                    break
                }
                silent += 1
                if silent >= options.maxSilentPolls { throw PrinterClientError.noResponse("Statusabfrage (~HS)") }
                try await Task.sleep(for: options.pollInterval)
            }
        }
    }

    /// Nach einem Verbindungsabbruch: neu verbinden, prüfen, ob der Drucker neu gestartet wurde, und das
    /// Nötige erneut senden bzw. vormerken.
    private func recover(after error: Error) async throws {
        var lastError = error
        while true {
            // Gibt nach erfolglosen Versuchen auf (wirft).
            try await reconnect(after: lastError)
            do {
                guard let first = try await client.hostStatus(characters: characters,
                                                              timeout: options.statusTimeout) else {
                    lastError = PrinterClientError.noResponse("Statusabfrage (~HS)")
                    continue
                }
                lastStatus = first
                let hadPartial = first.partialFormatInProgress
                if hadPartial {
                    // Teilformat im Drucker (beim Senden abgebrochen): nur dieses verwerfen.
                    try await client.send(command(ZPLCommand(.tilde, "JX")))
                }
                let verdict = try await restartVerdict(first: first, hadPartial: hadPartial)
                try await resume(after: verdict, first: first, hadPartial: hadPartial)
                return
            } catch where Self.isConnectionError(error) {
                lastError = error
            }
        }
    }

    /// Nach dem Wiederverbinden je nach Neustart-Prüfung fortsetzen (`first`: erste Antwort nach dem
    /// Verbinden, `hadPartial`: ein Teilformat wurde per `~JX` verworfen).
    private func resume(after verdict: RestartVerdict, first: HostStatus, hadPartial: Bool) async throws {
        if verdict == .restarted {
            if unverified > 0 {
                // Ein Format, das der Drucker länger als idleConfirmInterval vorbereitete, sah wie fertig aus –
                // ob es vor dem Neustart gedruckt wurde, lässt sich nicht prüfen (erneut senden könnte doppelt
                // drucken).
                uncertain += unverified
                onEvent(.uncertain(labels: unverified))
                unverified = 0
            }
            if !flights.isEmpty {
                onEvent(.resending(labels: flightsToResend()))
            }
            // Kopf, ^JZY und Merker erneut; die Formate selbst gehen mit Vorrang über readyForNext.
            try await resendHead()
            return
        }
        // Behalten bzw. nicht prüfbar: Was im Drucker liegt, druckt er selbst – nichts erneut senden.
        let tailIndex: Int? = flights.last?.written == false ? flights.count - 1 : nil
        let writtenCount = flights.count - (tailIndex == nil ? 0 : 1)
        // Über einen Verbindungsabbruch hinweg nicht prüfen, ob der Drucker wartende Formate zählt.
        for index in flights.indices { flights[index].behind = false }
        if verdict == .kept, writtenCount > 0 {
            // Das jüngste vollständig gesendete Format, dessen Ankommen noch keine Antwort zeigte (nie im
            // Puffer, nie begonnen): Seine Daten können mit der Verbindung verloren sein. Angekommen nur,
            // wenn die erste Antwort es zeigt; sonst nicht raten (wie „nicht prüfbar“).
            let last = writtenCount - 1
            let state = flights[last].state
            if !state.queued && !state.started {
                let shown = first.formatsInReceiveBuffer > 0
                    || (writtenCount == 1 ? first.labelsRemainingInBatch > 0
                                          : first.labelsRemainingInBatch > flights[0].state.remaining)
                if first.formatsInReceiveBuffer > 0 {
                    flights[last].state.queued = true
                    flights[last].state.queuedRest = first.labelsRemainingInBatch
                }
                if !shown {
                    flights[last].state.unconfirmed = true
                    uncertain += state.quantity
                    onEvent(.uncertain(labels: state.quantity))
                }
            }
        }
        if verdict == .unknown && writtenCount > 0 {
            // Nicht raten: erneut senden könnte doppelt drucken, nicht senden Etiketten auslassen.
            let missing = flights.prefix(writtenCount).reduce(0) {
                $0 + ($1.state.started && $1.state.remaining > 0 ? $1.state.remaining : $1.state.quantity)
            }
            uncertain += missing
            onEvent(.uncertain(labels: missing))
        }
        guard let tailIndex else { return }
        // Beim Senden des jüngsten Formats abgebrochen. Angekommen ist es, wenn kein Teilformat verworfen
        // wurde und der Drucker es meldet: allein im Drucker → Formate im Puffer oder Restetiketten;
        // hinter einem druckenden Format → Formate im Puffer.
        let busy = first.formatsInReceiveBuffer > 0 || first.labelsRemainingInBatch > 0
        let arrived = !hadPartial && verdict == .kept && (writtenCount == 0 ? busy : first.formatsInReceiveBuffer > 0)
        if !arrived {
            onEvent(.resending(labels: flights[tailIndex].state.quantity))
            try await client.send(flights[tailIndex].segment.data)
        }
        flights[tailIndex].written = true
        flights[tailIndex].state.fresh = true
        if arrived && first.formatsInReceiveBuffer > 0 {
            flights[tailIndex].state.queued = true
            flights[tailIndex].state.queuedRest = first.labelsRemainingInBatch
        }
    }

    /// Der Drucker wurde neu gestartet (Puffer weg): Was von den Formaten im Drucker zuletzt als gedruckt
    /// gemeldet war, zählt; der Rest jedes Formats (das druckende ab den zuletzt gemeldeten
    /// Restexemplaren, das wartende ganz) kommt – in derselben Reihenfolge und vor noch nicht gesendete
    /// Wiederholungen – auf die Liste der erneut zu sendenden, so geteilt, dass Pausen bzw. Schnitte an
    /// ihrer Stelle im Auftrag bleiben (``PacedJobPlan/Segment/forResend(remaining:)``). Liefert die Zahl
    /// der erneut zu sendenden Etiketten.
    ///
    /// Blieb zuletzt offen, welches von zwei Formaten druckte (``PacedFlightState/openPair(_:status:)``, das
    /// jüngere nicht gerade erst gesendet): Druckte schon das jüngere, ist das ältere fertig (erneut gesendet
    /// druckte es doppelt); druckte noch das ältere, fehlen sein Rest und das jüngere. Erneut nur, was in
    /// beiden Fällen fehlt (vom jüngeren so viele, wie der Rest meldete); der Rest ist nicht prüfbar:
    /// ``PacedJobEvent/uncertain(labels:)`` (wie `flights_to_resend` im CUPS-Backend).
    private func flightsToResend() -> Int {
        var forced: [Int?] = Array(repeating: nil, count: flights.count)
        let states = flights.map(\.state)
        if let applied = appliedStatus, flights.count == 2, flights[1].written, !states[1].fresh,
           PacedFlightState.openPair(states, status: applied) {
            forced[0] = 0
            forced[1] = applied.labelsRemainingInBatch
            uncertain += states[1].quantity
            onEvent(.uncertain(labels: states[1].quantity))
        }
        var items: [Flight] = []
        var count = 0
        for (index, flight) in flights.enumerated() {
            let quantity = flight.state.quantity
            let remaining = min(quantity, forced[index] ?? (flight.state.started && flight.state.remaining > 0
                                                                ? flight.state.remaining : quantity))
            let printed = quantity - remaining
            if printed > 0 {
                if flight.reprint {
                    reprintDone += printed
                    reprinted += printed
                } else {
                    completed += printed
                }
            }
            // Spätere Teile ohne erneutes ^ST (Uhr).
            for (index, piece) in (remaining > 0 ? flight.segment.forResend(remaining: remaining) : []).enumerated() {
                let segment = index == 0 ? piece : piece.withoutClockFormats(characters: characters)
                items.append(Flight(segment: segment, reprint: flight.reprint))
            }
            count += remaining
        }
        flights.removeAll()
        count += resendQueue.reduce(0) { $0 + $1.segment.quantity }
        resendQueue = items + resendQueue
        reportProgress()
        return count
    }

    /// Nach einem Neustart des Druckers: Kopf (mit `~JA`-Pause) samt `^JZY` und den Merker erneut senden.
    private func resendHead() async throws {
        try await client.sendJob(head, cancelPrefixLength: headSplit, delayMilliseconds: headDelay)
        if sessionArmed {
            try await client.storeVolatileMarker(Self.markerPath, characters: characters)
        }
    }

    // MARK: Verbindung

    static func isConnectionError(_ error: Error) -> Bool {
        if error is TransportError { return true }
        if case PrinterClientError.transport = error { return true }
        if case PrinterClientError.noResponse = error { return true }
        return false
    }

    /// Führt `body` aus und wiederholt es nach einem Verbindungsabbruch (Kopf, Rest – beides darf
    /// doppelt ankommen, es druckt nichts).
    private func withReconnect(_ body: () async throws -> Void) async throws {
        while true {
            do {
                try await body()
                return
            } catch where Self.isConnectionError(error) {
                try await reconnect(after: error)
            }
        }
    }

    /// Verbindet neu (mit wachsendem Abstand); wirft den ursprünglichen Fehler nach
    /// ``PacedJobOptions/maxReconnectAttempts`` erfolglosen Versuchen.
    private func reconnect(after error: Error) async throws {
        var lastError = error
        var delay = options.reconnectDelay
        for attempt in 1...max(1, options.maxReconnectAttempts) {
            guard options.maxReconnectAttempts > 0 else { break }
            onEvent(.connectionLost(attempt: attempt, message: Self.describe(lastError)))
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(30))
            do {
                await client.disconnect()
                try await client.connect()
                onEvent(.reconnected)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// `~JA`: leert den Drucker – in einem eigenen, nicht abgebrochenen Task.
    private func cancelOnPrinter() async {
        let client = self.client
        let data = command(ZPL.cancelAll())
        await Task {
            try? await client.send(data)
        }.value
    }

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
        return String(describing: error)
    }
}
