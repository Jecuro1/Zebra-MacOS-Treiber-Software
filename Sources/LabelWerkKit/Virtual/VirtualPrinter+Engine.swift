import Foundation
import LabelWerkRender

// MARK: - Druckwerk des virtuellen Druckers
//
// Ohne Druckzeit (Standard) druckt der virtuelle Drucker ein Format, sobald es vollständig
// empfangen ist und kein Fehler vorliegt. Mit ``VirtualPrinter/setPrintTime(_:)`` arbeitet er wie ein
// echter Drucker: Formate warten im Empfangspuffer, das erste wird Exemplar für Exemplar gedruckt
// (je Exemplar die Druckzeit). `~HS` meldet dann `formats in receive buffer` (noch nicht begonnene
// Formate) und `labels remaining in batch` (verbleibende Exemplare einschließlich des gerade
// gedruckten).
//
// Wie ein Zebra-Drucker im Abreißmodus schiebt er das Medium an die Abreißkante vor, wenn nach dem
// letzten Exemplar eines Formats kein weiteres im Puffer liegt (für ihn endet dort der Auftrag; vor
// dem nächsten Etikett folgt der Rückzug). ``VirtualPrinter/tearOffAdvances`` zählt diese Vorschübe,
// ``VirtualPrinter/maxWaitingFormats`` die höchste Zahl wartender Formate hinter einem druckenden.
//
// Fehler während des Drucks (Papier oder Farbband leer, Kopf offen) unterbrechen das Exemplar, das
// gerade gedruckt wird: Mit `^JZY` (Standard der Firmware) wird es nach dem Beheben erneut gedruckt,
// mit `^JZN` ist es verloren (``VirtualPrinter/spoiledLabels``). Eine Pause dagegen lässt das
// laufende Exemplar fertig drucken und hält erst danach an.

extension VirtualPrinter {

    /// Ein empfangenes Format in der Druckwarteschlange.
    struct QueuedFormat: Sendable {
        var label: RenderedLabel
        /// Noch zu druckende Exemplare (einschließlich des gerade gedruckten).
        var remaining: Int
        /// Kennung je Exemplar im ``printLog`` (Inhalt der `^FD`-Felder bzw. Prüfsumme).
        var record: String
        /// Der Druck hat begonnen (zählt nicht mehr als „Format im Puffer“).
        var started = false
        /// Aus dem Puffer genommen und in Vorbereitung (``VirtualPrinter/setRenderTime(_:)``): zählt weder
        /// als „Format im Puffer“ noch mit Restexemplaren.
        var preparing = false
        /// Schon in ``renderedLabels`` eingetragen (je Format einmal).
        var listed = false
        /// `^PQq,p,0,N`: Pause nach je p Exemplaren und am Ende der Menge (nur mit
        /// ``VirtualPrinter/setQuantityPauses(_:)``); 0 = keine.
        var pauseEvery = 0
        /// Bereits gedruckte Exemplare dieses Formats.
        var done = 0
        /// Zählt ab hier im Puffer und kann beginnen (``VirtualPrinter/setCountLag(_:)``).
        var countedAt = ContinuousClock.now
    }

    /// Fehlerzustände, die sich planen lassen.
    public enum Fault: String, Sendable, CaseIterable {
        /// Etiketten (Papier) leer.
        case mediaOut
        /// Farbband leer (wirkt nur im Thermotransfer-Modus).
        case ribbonOut
        /// Druckkopf geöffnet.
        case headOpen
        /// Pause (wie die Pause-Taste) – unterbricht kein Etikett.
        case paused
    }

    struct ScheduledFault: Sendable {
        var fault: Fault
        /// Exemplare, die vor dem Fehler noch fehlerfrei gedruckt werden.
        var labelsBeforeFault: Int
        var clearAfter: Duration?
        var pauseAfterRecovery: Bool
        /// Der Fehler tritt direkt nach dem letzten fehlerfreien Exemplar auf, statt das nächste zu
        /// unterbrechen (z. B. die Rolle endet genau mit dem Auftrag).
        var betweenLabels = false
    }

    /// Höchstzahl der Einträge in ``printLog`` (die neuesten bleiben).
    public static let printLogLimit = 100_000

    // MARK: Öffentliche Simulation

    /// Druckzeit je Etikett; `nil` (Standard) druckt sofort. Mit Druckzeit verhält sich der Drucker
    /// wie ein echter: Formate liegen im Puffer, `~HS` meldet Formate und Restetiketten.
    public func setPrintTime(_ duration: Duration?) {
        if let duration, duration > .zero {
            printTime = duration
        } else {
            printTime = nil
            engineTask?.cancel()
            engineTask = nil
        }
        flushQueue()
    }

    /// Aktuelle Druckzeit je Etikett (`nil` = sofort).
    public var currentPrintTime: Duration? { printTime }

    /// Vorbereitungszeit eines Formats (nur mit Druckzeit): Verlässt ein Format den Puffer, baut der
    /// Drucker es so lange auf, bevor er druckt – währenddessen meldet `~HS` weder ein Format im Puffer
    /// noch Restetiketten (wie das Testgerät `render_time` des CUPS-Backends). `nil` = keine.
    public func setRenderTime(_ duration: Duration?) {
        renderTime = duration.flatMap { $0 > .zero ? $0 : nil }
    }

    /// Testhilfe (nur mit Druckzeit): Sobald ``printLog`` `count` Einträge hat, wird kein weiteres
    /// Exemplar fertig – das laufende bleibt in Arbeit, als bräuchte es beliebig lange (`~HS` meldet es
    /// weiter unter den Restetiketten; kein Fehler, keine Pause). So lässt sich ein Zustand mitten in
    /// einer Menge festhalten, bis der Sender ihn gesehen hat, z. B. vor einem Neustart. Der Halt endet
    /// mit ``releasePrintHold()`` oder einem Neustart (`~JR`, ``restartDevice()``).
    public func holdPrinting(atLogCount count: Int) {
        printHoldAt = max(0, count)
        heldStatusQueryCount = 0
    }

    /// `~HS`-Abfragen, die eintrafen, während ``holdPrinting(atLogCount:)`` ein Exemplar festhielt (wie
    /// `held_status_queries` im Testgerät des CUPS-Backends). Der Sender fragt erst nach dem Auswerten der
    /// vorigen Antwort erneut: Ab drei hat er mindestens zwei Antworten mit dem festgehaltenen Stand
    /// ausgewertet – ein Test wartet darauf statt auf eine feste Zeit.
    public var heldStatusQueries: Int { heldStatusQueryCount }

    /// Hebt ``holdPrinting(atLogCount:)`` auf; das laufende Exemplar wird danach fertig.
    public func releasePrintHold() {
        printHoldAt = nil
    }

    /// Hält ``holdPrinting(atLogCount:)`` gerade ein Exemplar fest?
    var printHeld: Bool {
        guard let printHoldAt else { return false }
        return printLogEntries.count >= printHoldAt
    }

    /// Eine verspätete `~HS`-Antwort (``lateStatusReplies``).
    public struct LateStatusReply: Sendable, Hashable {
        public var formatsInBuffer: Int
        public var labelsRemaining: Int
    }

    /// Testhalt „verspätete Antwort“: Die erste `~HS`-Abfrage, nachdem das druckende Format mit dem
    /// Etikett `record` (Eintrag in ``printLog``) angekommen ist, beantwortet der Drucker erst, wenn dieses
    /// Format zu drucken beginnt (das vorige also fertig ist), höchstens nach `limit` – mit dem Stand von
    /// dann (langsamer Rückkanal; wie `late_status` im Testgerät des CUPS-Backends, dort mit fester
    /// Verzögerung). Die Antwort sieht das neue Format so nie im Puffer: Es druckt schon. An den
    /// Druckbeginn statt an eine Zeit gebunden, damit ein überlasteter Thread-Pool im parallelen Testlauf
    /// den Fall nicht verschiebt.
    public func delayStatusReply(afterLabel record: String, atMost limit: Duration = .milliseconds(400)) {
        lateStatus[record] = limit
    }

    /// Bisher verspätet beantwortete `~HS`-Abfragen.
    public var lateStatusReplies: [LateStatusReply] { lateStatusLog }

    /// Eine `~HS`-Abfrage: verspätet beantworten (``delayStatusReply(afterLabel:atMost:)``)? Dann `true`.
    func holdStatusReply() -> Bool {
        guard let target = lateStatusTarget, !lateStatusHeld else { return false }
        if queued.contains(where: { $0.record == target.record && $0.started }) {
            lateStatusTarget = nil
            return false
        }
        lateStatusHeld = true
        lateStatusGeneration += 1
        let generation = lateStatusGeneration
        Task { [weak self] in
            try? await Task.sleep(for: target.limit)
            await self?.answerLateStatus(generation: generation)
        }
        return true
    }

    /// Das erste Format beginnt zu drucken: eine darauf wartende `~HS`-Abfrage beantworten.
    func formatStarted() {
        if lateStatusHeld, let target = lateStatusTarget, queued.first?.record == target.record {
            answerLateStatus()
        }
    }

    /// Beantwortet die zurückgehaltene `~HS`-Abfrage (``delayStatusReply(afterLabel:atMost:)``); mit
    /// `generation` nur, wenn es noch dieselbe ist (Höchstdauer abgelaufen).
    func answerLateStatus(generation: Int? = nil) {
        guard lateStatusHeld, generation == nil || generation == lateStatusGeneration else { return }
        lateStatusHeld = false
        lateStatusTarget = nil
        let status = hostStatus()
        lateStatusLog.append(LateStatusReply(formatsInBuffer: status.formatsInReceiveBuffer,
                                             labelsRemaining: status.labelsRemainingInBatch))
        respond(status.responseText)
        deliver()
    }

    /// Testhilfe „rechtzeitig versorgt“ (nur mit Druckzeit): Ein Exemplar wird erst fertig, wenn seit seinem
    /// Druckbeginn mindestens `count` `~HS`-Abfragen angekommen sind (höchstens 3 s zusätzlich; 0 = aus).
    /// Der Sender fragt erst nach dem Auswerten der vorigen Antwort erneut – mit 2 hat er eine Antwort, die
    /// das Exemplar druckend zeigt, ausgewertet und das nächste Format davor gesendet. Wartet ein Format,
    /// außerdem erst, wenn eine Abfrage angekommen ist, nachdem es im Puffer zählt (``setCountLag(_:)``):
    /// Deren Antwort zeigt es wartend, bevor das ältere fertig ist. Ein Vorschub an die Abreißkante kommt dann
    /// nur noch daher, dass der Sender ein Format zurückhält, nie von einem überlasteten Thread-Pool im
    /// parallelen Testlauf (wie `min_queries` im Testgerät des CUPS-Backends).
    public func requireStatusQueries(perLabel count: Int) {
        statusQueriesPerLabel = max(0, count)
    }

    /// Ein gerade empfangenes druckendes Format zählt erst nach `lag` unter „Formate im Puffer“ (und kann erst
    /// dann beginnen) – ein Drucker, der es kurz danach verbucht; die erste Antwort nach dem Senden sieht es
    /// evtl. noch nicht (Testgerät `count_lag` des CUPS-Backends). `nil` = sofort.
    public func setCountLag(_ lag: Duration?) {
        countLag = lag.flatMap { $0 > .zero ? $0 : nil }
    }

    /// Wie ``setCountLag(_:)``, nur für das nächste Format mit dem Etikett `record` (Eintrag in ``printLog``),
    /// z. B. so lang, dass es bis zu einem Neustart nie zählt (wie `count_lag_for` im Testgerät).
    public func setCountLag(_ lag: Duration, forLabel record: String) {
        countLagByRecord[record] = lag
    }

    /// `false`: Ein Format, das hinter einem druckenden wartet, zählt nicht unter „Formate im Puffer“
    /// (ein Drucker, der es schon vorbereitet; Testgerät `counts_waiting` des CUPS-Backends).
    public func setCountsWaitingFormats(_ on: Bool) {
        countsWaitingFormats = on
    }

    /// Plant einen Fehler: Nach `afterLabels` weiteren fehlerfrei gedruckten Exemplaren tritt `fault`
    /// mitten im nächsten Exemplar auf. Mit `clearAfter` wird der Fehler nach dieser Zeit behoben
    /// (neue Rolle eingelegt, Kopf geschlossen); `pauseAfterRecovery` lässt den Drucker danach
    /// pausiert stehen, bis `~PS` bzw. die Pause-Taste ihn fortsetzt (wie viele Zebra-Modelle nach
    /// „Papier leer“). Ohne Druckzeit (``setPrintTime(_:)``) wirkt der Fehler ebenso, nur ohne Zeit.
    /// Mit `betweenLabels` tritt der Fehler direkt nach dem `afterLabels`-ten Exemplar auf, ohne ein
    /// Exemplar zu unterbrechen – auch nach dem letzten Etikett eines Auftrags (die Rolle endet genau mit
    /// dem Auftrag).
    public func scheduleFault(_ fault: Fault, afterLabels: Int, clearAfter: Duration? = nil,
                              pauseAfterRecovery: Bool = false, betweenLabels: Bool = false) {
        scheduledFault = ScheduledFault(fault: fault, labelsBeforeFault: max(0, afterLabels),
                                        clearAfter: clearAfter, pauseAfterRecovery: pauseAfterRecovery,
                                        betweenLabels: betweenLabels)
    }

    /// Verwirft einen noch nicht eingetretenen geplanten Fehler.
    public func cancelScheduledFault() {
        scheduledFault = nil
    }

    /// Setzt oder behebt einen Fehlerzustand (wie ``setMediaOut(_:)`` usw.).
    public func setFault(_ fault: Fault, _ on: Bool) {
        switch fault {
        case .mediaOut: setMediaOut(on)
        case .ribbonOut: setRibbonOut(on)
        case .headOpen: setHeadOpen(on)
        case .paused: setPaused(on)
        }
    }

    /// `^JZ`-Einstellung: Etikett nach einem Fehler erneut drucken.
    public var reprintsAfterError: Bool { reprintAfterError }

    /// Stellt `^JZ` ein (wie `^XA^JZY^XZ` bzw. `^XA^JZN^XZ`).
    public func setReprintAfterError(_ on: Bool) {
        reprintAfterError = on
    }

    /// Ein Eintrag je gedrucktem Exemplar, älteste zuerst (höchstens ``printLogLimit``): der Inhalt
    /// der `^FD`-Felder des Formats (mit „|“ verbunden), sonst eine Prüfsumme des Formats.
    public var printLog: [String] { printLogEntries }

    /// Exemplare, deren Druck ein Fehler unterbrochen hat und die wegen `^JZN` nicht erneut gedruckt
    /// wurden.
    public var spoiledLabels: Int { spoiledCount }

    /// Verwirft ``printLog`` und ``spoiledLabels``.
    public func clearPrintLog() {
        printLogEntries.removeAll()
        spoiledCount = 0
    }

    /// `true`, solange Formate auf den Druck warten oder gedruckt werden.
    public var isPrintingOrQueued: Bool { !queued.isEmpty }

    /// Vorschübe an die Abreißkante: Nach dem letzten Exemplar eines Formats lag kein weiteres Format im
    /// Puffer – für den Drucker endete dort ein Auftrag (im Abreißmodus Vorschub, vor dem nächsten
    /// Etikett Rückzug).
    public var tearOffAdvances: Int { advanceLog.count }

    /// Je Vorschub an die Abreißkante die Zahl der bis dahin gedruckten Exemplare (``printLog``).
    public var tearOffAdvanceAfter: [Int] { advanceLog }

    /// Höchstzahl der Formate, die im Puffer warteten, während ein anderes gedruckt wurde.
    public var maxWaitingFormats: Int { maxWaitingCount }

    /// Simuliert gewollte Pausen aus `^PQq,p,0,N` (Pause nach je p Exemplaren und – wie am ZD421
    /// beobachtet – am Ende der Menge). Standard: aus.
    public func setQuantityPauses(_ on: Bool) {
        simulateQuantityPauses = on
    }

    /// Je gewollter Pause (``setQuantityPauses(_:)``) die Zahl der bis dahin gedruckten Exemplare.
    public var programmedPauses: [Int] { programmedPauseLog }

    /// Setzt ``tearOffAdvances``, ``maxWaitingFormats`` und ``programmedPauses`` zurück.
    public func resetPrintCounters() {
        advanceLog.removeAll()
        maxWaitingCount = 0
        programmedPauseLog.removeAll()
    }

    // MARK: Ablauf

    /// Druckt wartende Formate, sobald der Drucker bereit ist: ohne Druckzeit sofort, sonst startet
    /// das Druckwerk (sofern es nicht schon läuft).
    func flushQueue() {
        guard let printTime else {
            while canPrint, !queued.isEmpty {
                printNextCopy()
            }
            return
        }
        guard engineTask == nil, canPrint, !queued.isEmpty else { return }
        engineTask = Task { [weak self] in
            await self?.runEngine(printTime: printTime)
        }
    }

    /// Druckwerk im Zeitbetrieb: je Exemplar die Druckzeit, danach ist es gedruckt – sofern
    /// währenddessen kein Fehler aufgetreten ist.
    ///
    /// Wer das Druckwerk abbricht (``cancelAllFormats()``, ``setPrintTime(_:)``), setzt
    /// ``engineTask`` selbst zurück – ein abgebrochenes Druckwerk lässt es unverändert, damit es ein
    /// inzwischen neu gestartetes nicht austrägt.
    private func runEngine(printTime: Duration) async {
        while canPrint, !queued.isEmpty {
            if !queued[0].started, queued[0].countedAt > ContinuousClock.now {
                // Noch nicht verbucht (``setCountLag(_:)``).
                try? await Task.sleep(until: queued[0].countedAt, clock: .continuous)
                if Task.isCancelled { return }
                continue
            }
            if !queued[0].started, let renderTime {
                // Vorbereiten (Grafik aufbauen): weder im Puffer gezählt noch mit Restexemplaren.
                queued[0].preparing = true
                try? await Task.sleep(for: renderTime)
                if Task.isCancelled { return }
                guard !queued.isEmpty else { break }
                queued[0].preparing = false
                guard canPrint else { break }
            }
            queued[0].started = true
            labelStatusQueries = 0
            formatStarted()
            try? await Task.sleep(for: printTime)
            if Task.isCancelled { return }
            if statusQueriesPerLabel > 0 {
                // Testhilfe: erst fertig, wenn der Sender das Exemplar druckend sehen konnte.
                let deadline = ContinuousClock.now + .seconds(3)
                while !waitingFormatSeen || labelStatusQueries < statusQueriesPerLabel,
                      ContinuousClock.now < deadline, !queued.isEmpty, !hasPrintFault {
                    try? await Task.sleep(for: .milliseconds(1))
                    if Task.isCancelled { return }
                }
            }
            while printHeld {
                // Testhalt: Das Exemplar bleibt in Arbeit (``holdPrinting(atLogCount:)``).
                try? await Task.sleep(for: .milliseconds(2))
                if Task.isCancelled { return }
            }
            guard !queued.isEmpty else { break }
            if hasPrintFault {
                // Fehler während des Exemplars: Druck unterbrochen.
                interruptCurrentCopy()
                break
            }
            // Eine Pause wirkt erst nach dem laufenden Exemplar.
            printNextCopy()
        }
        engineTask = nil
    }

    /// Konnte der Sender das wartende Format (hinter dem druckenden) schon im Puffer gezählt sehen? Erst eine
    /// Abfrage, die ankam, nachdem es zählt (``setCountLag(_:)``); während einer verspäteten Antwort
    /// (``delayStatusReply(afterLabel:atMost:)``) ist die Abfrage schon da – dann nicht warten.
    private var waitingFormatSeen: Bool {
        guard queued.count > 1, !queued[1].started, !lateStatusHeld else { return true }
        guard let lastStatusQueryAt else { return false }
        return lastStatusQueryAt >= queued[1].countedAt
    }

    /// Fehler, die ein laufendes Exemplar unterbrechen (eine Pause gehört nicht dazu).
    var hasPrintFault: Bool {
        headOpen || mediaOut || (ribbonOut && isThermalTransfer)
    }

    /// Druckt ein Exemplar des ersten wartenden Formats – oder löst den geplanten Fehler aus.
    func printNextCopy() {
        guard !queued.isEmpty else { return }
        if var planned = scheduledFault {
            if planned.labelsBeforeFault <= 0 {
                scheduledFault = nil
                trigger(planned)
                guard !planned.betweenLabels else { return }
                queued[0].started = true
                interruptCurrentCopy()
                return
            }
            planned.labelsBeforeFault -= 1
            scheduledFault = planned
            if planned.betweenLabels, planned.labelsBeforeFault == 0 {
                commitCopy()
                scheduledFault = nil
                trigger(planned)
                return
            }
        }
        commitCopy()
    }

    /// Ein Exemplar des ersten Formats ist gedruckt.
    private func commitCopy() {
        var entry = queued[0]
        entry.started = true
        if !entry.listed {
            entry.listed = true
            printed.append(entry.label)
            if printed.count > Self.historyLimit { printed.removeFirst(printed.count - Self.historyLimit) }
        }
        advanceMedia(labels: 1, lengthDots: entry.label.heightDots)
        printLogEntries.append(entry.record)
        if printLogEntries.count > Self.printLogLimit {
            printLogEntries.removeFirst(printLogEntries.count - Self.printLogLimit)
        }
        entry.remaining -= 1
        entry.done += 1
        let finished = entry.remaining <= 0
        if finished {
            queued.removeFirst()
            if queued.isEmpty { advanceLog.append(printLogEntries.count) }
        } else {
            queued[0] = entry
        }
        if simulateQuantityPauses, entry.pauseEvery > 0, finished || entry.done % entry.pauseEvery == 0 {
            paused = true
            programmedPauseLog.append(printLogEntries.count)
        }
    }

    /// Ein Fehler hat das laufende Exemplar unterbrochen: mit `^JZY` bleibt es zum erneuten Druck
    /// stehen, mit `^JZN` ist es verloren (das Medium ist trotzdem vorgeschoben).
    private func interruptCurrentCopy() {
        guard !queued.isEmpty, !reprintAfterError else { return }
        spoiledCount += 1
        advanceMedia(labels: 1, lengthDots: queued[0].label.heightDots)
        queued[0].remaining -= 1
        if queued[0].remaining <= 0 {
            queued.removeFirst()
            if queued.isEmpty { advanceLog.append(printLogEntries.count) }
        }
    }

    private func trigger(_ planned: ScheduledFault) {
        switch planned.fault {
        case .mediaOut:
            mediaOut = true
            store.force("media.status", "out")
            calibrationNeeded = true
        case .ribbonOut:
            ribbonOut = true
        case .headOpen:
            headOpen = true
            store.force("head.latch", "open")
        case .paused:
            paused = true
        }
        guard let delay = planned.clearAfter else { return }
        faultRecoveryTask?.cancel()
        let fault = planned.fault
        let pause = planned.pauseAfterRecovery
        faultRecoveryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.recover(from: fault, pause: pause)
        }
    }

    private func recover(from fault: Fault, pause: Bool) {
        faultRecoveryTask = nil
        if pause { paused = true }
        setFault(fault, false)
    }

    /// `~JA`, Neustart: alle wartenden Formate verwerfen (auch das gerade gedruckte).
    func cancelAllFormats() {
        queued.removeAll()
        engineTask?.cancel()
        engineTask = nil
    }

    // MARK: Kennung je Exemplar

    /// Kennung eines Formats für ``printLog``: die `^FD`-Daten (mit „|“ verbunden, höchstens 200
    /// Zeichen), sonst eine FNV-1a-Prüfsumme des Formattexts.
    static func printRecord(forFormat text: String) -> String {
        var fields: [String] = []
        var rest = Substring(text)
        while let start = rest.range(of: "^FD", options: .caseInsensitive) {
            let after = rest[start.upperBound...]
            let end = after.firstIndex(of: "^") ?? after.endIndex
            fields.append(String(after[..<end]))
            rest = after[end...]
            if fields.joined(separator: "|").count > 200 { break }
        }
        if !fields.isEmpty { return String(fields.joined(separator: "|").prefix(200)) }
        return "fnv:" + fnv1a(Array(text.utf8))
    }

    /// Kennung für Etiketten ohne Formattext (EPL, CPCL, Berichte).
    static func printRecord(for label: RenderedLabel) -> String {
        "label:\(label.widthDots)x\(label.heightDots)#\(label.elements.count)"
    }

    static func fnv1a(_ bytes: [UInt8]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: max(0, 16 - digits.count)) + digits
    }
}
