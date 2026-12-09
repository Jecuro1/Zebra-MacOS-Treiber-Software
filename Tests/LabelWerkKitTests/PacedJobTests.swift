import Foundation
import Testing
@testable import LabelWerkKit

// MARK: - Hilfen

/// Sammelt Ereignisse eines Auftrags (aus beliebigen Threads).
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PacedJobEvent] = []

    func append(_ event: PacedJobEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var events: [PacedJobEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var waitReasons: [PacedJobWaitReason] {
        events.compactMap { if case .waiting(let reason, _, _) = $0 { return reason } else { return nil } }
    }

    var progress: [Int] {
        events.compactMap { if case .progress(let printed, _) = $0 { return printed } else { return nil } }
    }

    func contains(_ predicate: (PacedJobEvent) -> Bool) -> Bool { events.contains(where: predicate) }
}

/// Verbindung um einen virtuellen Drucker, die Verbindungsabbrüche und einen stummen Drucker simuliert.
private actor FlakyConnection: PrinterConnection {
    nonisolated let descriptor: ConnectionDescriptor
    let printer: VirtualPrinter
    private var broken = false
    private var opened = true
    private var failWriteContaining: String?
    private var loseWriteContaining: String?
    private var dropReplyContaining: String?
    private(set) var muted = false
    private(set) var opens = 0

    init(printer: VirtualPrinter) {
        self.printer = printer
        self.descriptor = printer.descriptor
    }

    /// Die Verbindung bricht ab: Lesen/Schreiben scheitern, bis neu geöffnet wird.
    func breakConnection() { broken = true }
    /// Das nächste Schreiben, das `text` enthält, scheitert (und bricht die Verbindung ab).
    func failWrite(containing text: String) { failWriteContaining = text }
    /// Das nächste Schreiben, das `text` enthält, gelingt scheinbar, seine Daten erreichen den Drucker aber
    /// nie (die Verbindung bricht ab, während sie unterwegs sind – wie ein RST).
    func loseWrite(containing text: String) { loseWriteContaining = text }
    /// Antworten des Druckers verwerfen (Drucker ohne `~HS`).
    func mute(_ on: Bool) { muted = on }
    /// Antworten verwerfen, die `text` enthalten (z. B. Drucker ohne `^HW`).
    func dropReplies(containing text: String?) { dropReplyContaining = text }

    /// Wie bei TCP bemerkt die Verbindung den Abbruch erst beim nächsten Lesen/Schreiben.
    var isOpen: Bool { opened }

    func open() async throws {
        opens += 1
        broken = false
        opened = true
        try await printer.open()
    }

    func close() async {
        opened = false
    }

    func write(_ data: Data) async throws {
        guard opened, !broken else { throw TransportError.ioError("Verbindung unterbrochen") }
        if let marker = failWriteContaining, String(decoding: data, as: UTF8.self).contains(marker) {
            failWriteContaining = nil
            broken = true
            throw TransportError.ioError("Verbindung beim Senden unterbrochen")
        }
        if let marker = loseWriteContaining, String(decoding: data, as: UTF8.self).contains(marker) {
            loseWriteContaining = nil
            broken = true
            return
        }
        try await printer.write(data)
    }

    func read(timeout: Duration) async throws -> Data {
        guard opened, !broken else { throw TransportError.ioError("Verbindung unterbrochen") }
        let data = try await printer.read(timeout: timeout)
        if let text = dropReplyContaining, String(decoding: data, as: UTF8.self).contains(text) { return Data() }
        return muted ? Data() : data
    }
}

private enum Paced {
    /// Schnelle Abfragen für Tests.
    static let options = PacedJobOptions(pollInterval: .milliseconds(5), waitPollInterval: .milliseconds(25),
                                         statusTimeout: .milliseconds(500), maxReconnectAttempts: 5,
                                         reconnectDelay: .milliseconds(10), maxSilentPolls: 3,
                                         idleConfirmInterval: .milliseconds(30))

    /// ZPL-Auftrag mit je einem Format pro Etikett („L1“ …), Kopf und Ende.
    static func job(labels: Int, quantity: Int = 1, prefix: String = "L") -> Data {
        var text = "~JA\n~SD15\n^XA^MFF,F^XZ\n"
        for index in 1...labels {
            text += "^XA\n^MTT\n^PW400\n^LL200\n^FO10,10^A0N,30,30^FD\(prefix)\(index)^FS\n^PQ\(quantity)\n^XZ\n"
        }
        return Data(text.utf8)
    }

    static func expectedLog(labels: Int, quantity: Int = 1, prefix: String = "L") -> [String] {
        (1...labels).flatMap { index in Array(repeating: "\(prefix)\(index)", count: quantity) }
    }

    /// Reihenfolgen eines Nachdrucks: direkt nach dem unterbrochenen Etikett oder – mit Vorauslauf wartete
    /// das nächste Format beim Fehler schon im Puffer und druckt davor – nach diesem.
    static func reprintOrders(_ before: [String], reprint: [String], after: [String]) -> [[String]] {
        var orders = [before + reprint + after]
        if let next = after.first, !reprint.isEmpty {
            orders.append(before + [next] + reprint + Array(after.dropFirst()))
        }
        return orders
    }

    /// Wartet (höchstens `seconds`), bis `condition` erfüllt ist.
    static func waitUntil(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }
}

// MARK: - Zerlegen

@Suite("PacedJobPlan – Auftrag in Etiketten zerlegen")
struct PacedJobPlanTests {

    @Test("Kopf, druckende Formate samt vorangehender Daten, Rest – lückenlos")
    func splitsJobEncoderShape() throws {
        let text = "~JA\n~SD15\n^XA^MFF,F^XZ\n^XA\n^FO0,0^FDA^FS\n^PQ1\n^XZ\n^XA^ST01,02,2026,10,00,00,M^XZ\n"
            + "^XA^FO0,0^FDB^FS^PQ3,0,0,N^XZ\nENDE\n"
        let plan = PacedJobPlan.split(Data(text.utf8))
        #expect(String(decoding: plan.prologue, as: UTF8.self) == "~JA\n~SD15\n")
        #expect(plan.segments.count == 2)
        #expect(String(decoding: plan.segments[0].data, as: UTF8.self) == "^XA^MFF,F^XZ\n^XA\n^FO0,0^FDA^FS\n^PQ1\n^XZ")
        #expect(String(decoding: plan.segments[1].data, as: UTF8.self)
                == "\n^XA^ST01,02,2026,10,00,00,M^XZ\n^XA^FO0,0^FDB^FS^PQ3,0,0,N^XZ")
        #expect(plan.segments.map(\.quantity) == [1, 3])
        #expect(plan.totalLabels == 4)
        #expect(String(decoding: plan.epilogue, as: UTF8.self) == "\nENDE\n")
        let joined = plan.prologue + plan.segments.reduce(Data()) { $0 + $1.data } + plan.epilogue
        #expect(joined == Data(text.utf8))
    }

    @Test("Eigene Steuerzeichen („Intern“): übergeben und erkannt")
    func customPrefixes() throws {
        let text = "$JA\n$SD10\n@XA@FO0;0@FDX@FS@PQ2@XZ\n@XA@FO0;0@FDY@FS@XZ\n"
        let given = ControlCharacters(formatPrefix: UInt8(ascii: "@"), controlPrefix: UInt8(ascii: "$"),
                                      delimiter: UInt8(ascii: ";"))
        let plan = PacedJobPlan.split(Data(text.utf8), characters: given)
        #expect(plan.segments.map(\.quantity) == [2, 1])
        #expect(String(decoding: plan.prologue, as: UTF8.self) == "$JA\n$SD10\n")

        let detected = PacedJobPlan.detectCharacters(in: Data(text.utf8))
        #expect(detected.formatPrefix == UInt8(ascii: "@"))
        #expect(detected.controlPrefix == UInt8(ascii: "$"))
        #expect(PacedJobPlan.split(Data(text.utf8)).segments.count == 2)
        // Standardzeichen werden als solche erkannt.
        #expect(PacedJobPlan.detectCharacters(in: Data("~JA\n^XA^XZ".utf8)).isStandard)
    }

    @Test("Binärdaten (^GFB, ~DY) beenden kein Format")
    func skipsBinaryData() throws {
        var bytes = Data("^XA^FO0,0^GFB,6,6,1,".utf8)
        bytes += Data("^XZ^XA".utf8)            // 6 Binärbytes, die wie Befehle aussehen
        bytes += Data("^FS^PQ2^XZ\n".utf8)
        var job = Data("~DYR:LOGO,B,G,4,1,".utf8) + Data("^XA^".utf8)   // Binärdaten mit „^XA“
        job += bytes
        let plan = PacedJobPlan.split(job)
        #expect(plan.segments.count == 1)
        #expect(plan.segments[0].quantity == 2)
        #expect(plan.prologue.count == job.count - plan.segments[0].data.count - plan.epilogue.count)
        #expect(String(decoding: plan.epilogue, as: UTF8.self) == "\n")
    }

    @Test("Nicht druckende Formate (^DF, Einstellungen) zählen nicht als Etikett")
    func nonPrintingFormats() {
        let text = "^XA^DFR:FORM.ZPL^FO0,0^FN1^FS^XZ\n^XA^MMT^PR4^XZ\n^XA^XFR:FORM.ZPL^FN1^FDA^FS^XZ\n^XA^JUS^XZ\n"
        let plan = PacedJobPlan.split(Data(text.utf8))
        #expect(plan.segments.count == 1)
        #expect(plan.totalLabels == 1)
        #expect(String(decoding: plan.epilogue, as: UTF8.self) == "\n^XA^JUS^XZ\n")
        // Ohne druckende Formate bleibt alles im Rest.
        let none = PacedJobPlan.split(Data("~SD10\n^XA^MMT^XZ\n".utf8))
        #expect(none.segments.isEmpty)
        #expect(none.prologue + none.epilogue == Data("~SD10\n^XA^MMT^XZ\n".utf8))
    }

    @Test("Menge ersetzen (Rest nach Verbindungsabbruch)")
    func withQuantity() {
        let plan = PacedJobPlan.split(Data("^XA^FDA^FS^PQ12,0,0,N^XZ".utf8))
        let segment = try! #require(plan.segments.first)
        #expect(segment.quantity == 12)
        let rest = segment.withQuantity(3)
        #expect(String(decoding: rest.data, as: UTF8.self) == "^XA^FDA^FS^PQ3,0,0,N^XZ")
        #expect(rest.quantity == 3)
        #expect(rest.withQuantity(100).quantity == 100)
        #expect(String(decoding: rest.withQuantity(100).data, as: UTF8.self) == "^XA^FDA^FS^PQ100,0,0,N^XZ")
    }

    /// „Pausieren/Schneiden alle N“ (ARCHITECTURE.md §8): Ein Nachdruck aus `^PQ20,10,0,N` darf nicht
    /// `^PQ2,10,0,N` sein (der Drucker pausierte danach), einer aus einem zurückgehaltenen Schnittformat
    /// nicht `^PQ1,3,0,Y` + `^XB` (der Streifen bliebe im Drucker). Nach einem Neustart bleiben die
    /// Pausen an ihrer Stelle im Auftrag.
    @Test("Pause/Schnitt alle N: Nachdruck ohne Pause bzw. geschnitten, Wiederholung an der Grenze geteilt")
    func groupedQuantity() throws {
        let job = "~SD15\n^XA\n^FO0,0^FDA^FS\n^PQ20,10,0,N\n^XZ\n^XA\n^FO0,0^FDB^FS\n^PQ3,3,0,Y\n^XB\n^XZ\n"
            + "^XA^ST01,02,2026,10,00,00,M^XZ\n^XA\n^FO0,0^FDC^FS\n^PQ20,10,0,Y\n^XZ\n"
        let plan = PacedJobPlan.split(Data(job.utf8))
        // Zeilenenden zwischen den Formaten gehören zum folgenden Segment – ohne sie vergleichen.
        func flat(_ data: Data) -> String { String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\n", with: "") }
        func text(_ segments: [PacedJobPlan.Segment]) -> [String] { segments.map { flat($0.data) } }
        #expect(plan.segments.map(\.quantity) == [20, 3, 20])
        #expect(plan.segments.map { $0.quantityCommand?.group } == [10, 3, 10])
        #expect(plan.segments.map { $0.quantityCommand?.overridePause } == [false, true, true])
        #expect(plan.segments.map { $0.holdRange != nil } == [false, true, false])

        // Nachdruck: Pause-Format → ^PQk, Schnittformate → ^PQk,k,0,Y ohne ^XB.
        #expect(text(plan.reprintSegments(forLabels: [13, 14])) == ["^XA^FO0,0^FDA^FS^PQ2^XZ"])
        #expect(text(plan.reprintSegments(forLabels: [21])) == ["^XA^FO0,0^FDB^FS^PQ1,1,0,Y^XZ"])
        #expect(text(plan.reprintSegments(forLabels: [30, 31])) == ["^XA^FO0,0^FDC^FS^PQ2,2,0,Y^XZ"])
        #expect(flat(try #require(plan.labelData(22)))
                == "~SD15^XA^FO0,0^FDB^FS^PQ1,1,0,Y^XZ")
        #expect(flat(try #require(plan.labelData(1))) == "~SD15^XA^FO0,0^FDA^FS^PQ1^XZ")
        // Bereiche bleiben nach withQuantity/withoutClockFormats gültig.
        #expect(text([plan.segments[1].withQuantity(2).forReprint(quantity: 1)]) == ["^XA^FO0,0^FDB^FS^PQ1,1,0,Y^XZ"])

        // Wiederholung nach Neustart: 6 von 20 fertig → 4 bis zur Pause nach 10, dann 10.
        let pause = plan.segments[0]
        #expect(text(pause.forResend(remaining: 14)) == ["^XA^FO0,0^FDA^FS^PQ4,4,0,N^XZ",
                                                         "^XA^FO0,0^FDA^FS^PQ10,10,0,N^XZ"])
        #expect(text(pause.forResend(remaining: 10)) == ["^XA^FO0,0^FDA^FS^PQ10,10,0,N^XZ"])
        #expect(text(pause.forResend(remaining: 3)) == ["^XA^FO0,0^FDA^FS^PQ3,3,0,N^XZ"])
        #expect(pause.forResend(remaining: 20) == [pause])
        #expect(text(plan.segments[1].forResend(remaining: 2)) == ["^XA^FO0,0^FDB^FS^PQ2,2,0,Y^XB^XZ"])
        let cut = plan.segments[2]
        let pieces = cut.forResend(remaining: 12)
        #expect(pieces.map(\.quantity) == [2, 10])
        #expect(flat(pieces[0].data).hasSuffix("^FDC^FS^PQ2,2,0,Y^XZ"))
        #expect(flat(pieces[1].data).hasSuffix("^FDC^FS^PQ10,10,0,Y^XZ"))
        #expect(text([pieces[1].withoutClockFormats(characters: plan.characters).forReprint(quantity: 1)])
                == ["^XA^FO0,0^FDC^FS^PQ1,1,0,Y^XZ"])

        // Eigene Steuerzeichen, Wiederholungen (r) bleiben.
        let chars = ControlCharacters(formatPrefix: 0x21, controlPrefix: 0x23, delimiter: 0x3B)
        let custom = try #require(PacedJobPlan.split(Data("!XA!FDx!FS!PQ6;2;1;N!XZ".utf8), characters: chars).segments.first)
        #expect(String(decoding: custom.forReprint(quantity: 3).data, as: UTF8.self) == "!XA!FDx!FS!PQ3;0;1;N!XZ")
        #expect(text(custom.forResend(remaining: 3)) == ["!XA!FDx!FS!PQ1;1;1;N!XZ", "!XA!FDx!FS!PQ2;2;1;N!XZ"])
    }

    @Test("JobEncoder-Auftrag: ein Segment je Etikett, auch mit eigenen Steuerzeichen")
    func jobEncoderOutput() throws {
        let images = [KitTestSupport.gradientImage(width: 64, height: 40), KitTestSupport.gradientImage(width: 64, height: 40)]
        var settings = PrintSettings()
        settings.cancelJobsBeforePrint = true
        settings.darkness = 12
        let plain = try JobEncoder(language: .zpl, resolution: .dpi203, settings: settings, stock: nil)
            .encode(images: images, copies: 3, collate: true)
        let plan = PacedJobPlan.split(plain)
        #expect(plan.segments.count == 6)
        #expect(plan.totalLabels == 6)
        #expect(plan.prologue + plan.segments.reduce(Data()) { $0 + $1.data } + plan.epilogue == plain)

        settings.controlCharacters = ControlCharacters(formatPrefix: UInt8(ascii: "@"), controlPrefix: UInt8(ascii: "#"),
                                                       delimiter: UInt8(ascii: ";"))
        let custom = try JobEncoder(language: .zpl, resolution: .dpi203, settings: settings, stock: nil)
            .encode(images: images, copies: 2, collate: true)
        #expect(PacedJobPlan.split(custom, characters: settings.effectiveControlCharacters).totalLabels == 4)
        let detected = PacedJobPlan.split(custom)
        #expect(detected.totalLabels == 4)
        #expect(detected.characters.formatPrefix == UInt8(ascii: "@"))
        #expect(detected.characters.controlPrefix == UInt8(ascii: "#"))
    }
}

// MARK: - Virtueller Drucker mit Druckzeit

@Suite("VirtualPrinter – Druckzeit, Puffer, Fehler mitten im Etikett, ^JZ")
struct VirtualPrinterEngineTests {

    @Test("Mit Druckzeit meldet ~HS Formate im Puffer und Restetiketten")
    func timedStatus() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(200))
        _ = try await KitTestSupport.exchange(printer, "^XA^FO0,0^FDA^FS^PQ3^XZ^XA^FO0,0^FDB^FS^XZ")
        let status = try HostStatusParser.parse(Data(try await KitTestSupport.exchange(printer, "~HS").utf8))
        #expect(status.formatsInReceiveBuffer == 1)       // B wartet, A wird gedruckt
        // Restexemplare der laufenden Menge (3 × A, nicht B; unter Last kann das erste A schon fertig sein).
        #expect((2...3).contains(status.labelsRemainingInBatch))
        #expect(await Paced.waitUntil { await printer.printLog == ["A", "A", "A", "B"] })
        let idle = try HostStatusParser.parse(Data(try await KitTestSupport.exchange(printer, "~HS").utf8))
        #expect(!idle.isBusy)
    }

    @Test("Papier leer mitten im Etikett: ^JZY druckt es erneut, ^JZN verliert es")
    func reprintSemantics() async throws {
        for reprint in [true, false] {
            let printer = try await KitTestSupport.makePrinter()
            await printer.setPrintTime(.milliseconds(5))
            _ = try await KitTestSupport.exchange(printer, reprint ? "^XA^JZY^XZ" : "^XA^JZN^XZ")
            #expect(await printer.reprintsAfterError == reprint)
            await printer.scheduleFault(.mediaOut, afterLabels: 2)
            _ = try await KitTestSupport.exchange(printer, "^XA^FO0,0^FDX^FS^PQ5^XZ")
            #expect(await Paced.waitUntil { await printer.isMediaOut })
            #expect(await printer.printLog.count == 2)
            await printer.setMediaOut(false)
            #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
            #expect(await printer.printLog.count == (reprint ? 5 : 4))
            #expect(await printer.spoiledLabels == (reprint ? 0 : 1))
        }
    }

    @Test("Testhalt: das Exemplar nach N bleibt in Arbeit (Restetiketten gemeldet), bis Freigabe bzw. Neustart")
    func printHold() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(5))
        await printer.holdPrinting(atLogCount: 2)
        _ = try await KitTestSupport.exchange(printer, "^XA^FO0,0^FDA^FS^PQ5^XZ")
        #expect(await Paced.waitUntil { await printer.printLog.count == 2 })
        try await Task.sleep(for: .milliseconds(30))   // gehalten: nichts weiter
        #expect(await printer.printLog.count == 2)
        let held = try HostStatusParser.parse(Data(try await KitTestSupport.exchange(printer, "~HS").utf8))
        #expect(held.labelsRemainingInBatch == 3)
        #expect(!held.paused && held.formatsInReceiveBuffer == 0)
        await printer.releasePrintHold()
        #expect(await Paced.waitUntil { await printer.printLog == Array(repeating: "A", count: 5) })

        // Ein Neustart hebt den Halt auf: Danach druckt der Drucker wieder durch.
        await printer.clearPrintLog()
        await printer.holdPrinting(atLogCount: 1)
        _ = try await KitTestSupport.exchange(printer, "^XA^FO0,0^FDB^FS^PQ3^XZ")
        #expect(await Paced.waitUntil { await printer.printLog.count == 1 })
        await printer.restartDevice()
        _ = try await KitTestSupport.exchange(printer, "^XA^FO0,0^FDC^FS^PQ2^XZ")
        #expect(await Paced.waitUntil { await printer.printLog == ["B", "C", "C"] })
    }

    @Test("Simulationsvariable print_time_ms")
    func printTimeVariable() async throws {
        let printer = try await KitTestSupport.makePrinter()
        _ = try await KitTestSupport.exchange(printer, "! U1 setvar \"labelwerk.simulation.print_time_ms\" \"40\"\r\n")
        #expect(await printer.currentPrintTime == .milliseconds(40))
        let reply = try await KitTestSupport.exchange(printer, "! U1 getvar \"labelwerk.simulation.print_time_ms\"\r\n")
        #expect(reply.contains("\"40\""))
        _ = try await KitTestSupport.exchange(printer, "! U1 setvar \"labelwerk.simulation.print_time_ms\" \"0\"\r\n")
        #expect(await printer.currentPrintTime == nil)
    }
}

// MARK: - Sender

@Suite("PacedJobSender – Etikett für Etikett, warten und fortsetzen")
struct PacedJobSenderTests {

    /// `gated`: ``VirtualPrinter/requireStatusQueries(perLabel:)`` – ein Etikett wird erst fertig, wenn der
    /// Sender es druckend sehen konnte (unabhängig von der Last im parallelen Testlauf).
    private func makeTimedPrinter(printTime: Duration = .milliseconds(8),
                                  gated: Bool = false) async throws -> (VirtualPrinter, PrinterClient) {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(printTime)
        // Der Sender muss ^JZY selbst setzen.
        await printer.setReprintAfterError(false)
        if gated { await printer.requireStatusQueries(perLabel: 2) }
        let client = await KitTestSupport.makeClient(printer)
        return (printer, client)
    }

    @Test("Ohne Störung: jedes Etikett genau einmal, höchstens eins druckt und eins wartet")
    func plainRun() async throws {
        let (printer, client) = try await makeTimedPrinter()
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 6), cancelPrefixLength: 4, delayMilliseconds: 5, onEvent: log.append)
        #expect(result == PacedJobResult(printed: 6, total: 6, paced: true))
        #expect(await printer.printLog == Paced.expectedLog(labels: 6))
        #expect(await printer.reprintsAfterError)
        #expect(log.events.first == .started(total: 6, paced: true))
        #expect(log.events.last == .finished(printed: 6, total: 6))
        #expect(log.progress == Array(0...6))
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.contains("~JA\n~SD15\n^XA^JZY^XZ\n"))
        #expect(await printer.maxWaitingFormats <= 1)
    }

    @Test("Papier, Farbband, Druckkopf: Auftrag wartet und druckt danach jedes Etikett genau einmal",
          arguments: [VirtualPrinter.Fault.mediaOut, .ribbonOut, .headOpen])
    func resumesAfterFault(_ fault: VirtualPrinter.Fault) async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(fault, afterLabels: 3, clearAfter: .milliseconds(150))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 8), onEvent: log.append)
        #expect(result.printed == 8)
        #expect(await printer.printLog == Paced.expectedLog(labels: 8))
        #expect(await printer.spoiledLabels == 0)
        let expected: PacedJobWaitReason = fault == .mediaOut ? .mediaOut : fault == .ribbonOut ? .ribbonOut : .headOpen
        #expect(log.waitReasons == [expected])
        #expect(log.contains { if case .waiting(_, let printed, _) = $0 { return printed == 3 } else { return false } })
        #expect(log.contains { if case .resumed = $0 { return true } else { return false } })
    }

    /// macOS-CI („printed == 3“ schlug sporadisch fehl): Die erste `~HS`-Antwort nach L4 kommt erst, als L3
    /// fertig ist und L4 druckt. Ob noch L3 oder schon L4 druckt, zeigt keine Antwort direkt (ein Drucker, der
    /// L4 erst später verbucht, sähe genauso aus) – beim Fehler meldet der Sender den sicheren Stand: 2
    /// gedruckt (nie mehr als wirklich gedruckt). Danach geht der Auftrag vollständig weiter.
    @Test("Papier leer, die Antwort nach dem Senden des unterbrochenen Formats kam verspätet: sicherer Stand 2")
    func resumesAfterFaultLateReply() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(20), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 3, clearAfter: .milliseconds(150))
        await printer.delayStatusReply(afterLabel: "L4")
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 8), onEvent: log.append)
        #expect(result.printed == 8)
        #expect(await printer.printLog == Paced.expectedLog(labels: 8))
        #expect(await printer.lateStatusReplies.map(\.formatsInBuffer) == [0])
        #expect(log.contains { if case .waiting(.mediaOut, let printed, _) = $0 { return printed == 2 } else { return false } })
        #expect(log.progress.last == 8)
    }

    @Test("Pause nach behobenem Fehler wird mit ~PS aufgehoben")
    func resumesPauseAfterFault() async throws {
        let (printer, client) = try await makeTimedPrinter()
        await printer.scheduleFault(.mediaOut, afterLabels: 2, clearAfter: .milliseconds(100), pauseAfterRecovery: true)
        let log = EventLog()
        try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 5), onEvent: log.append)
        #expect(await printer.printLog == Paced.expectedLog(labels: 5))
        #expect(log.contains { $0 == .resumeSent })
        #expect(await !printer.isPaused)
    }

    @Test("Pause-Taste ohne Fehler: Auftrag wartet, bis der Drucker fortgesetzt wird")
    func waitsForManualPause() async throws {
        let (printer, client) = try await makeTimedPrinter()
        await printer.setPaused(true)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 3), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.paused] })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await printer.printLog.isEmpty)
        #expect(!log.contains { $0 == .resumeSent })
        await printer.setPaused(false)
        _ = try await job.value
        #expect(await printer.printLog == Paced.expectedLog(labels: 3))
    }

    /// „Pausieren alle 10“: Der Drucker hält mitten in `^PQ20,10,0,N` von selbst an (gewollte Pause, kein
    /// Fehler). Der Auftrag wartet mit „Drucker pausiert“, sendet kein `~PS`, druckt nichts nach und
    /// läuft nach der Pause-Taste weiter.
    @Test("Gewollte Pause mitten im Format: warten, kein ~PS, kein Nachdruck")
    func programmedPauseInBatch() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(10))
        await printer.scheduleFault(.paused, afterLabels: 10)
        let log = EventLog()
        let options = PacedJobOptions(pollInterval: .milliseconds(5), waitPollInterval: .milliseconds(25),
                                      reprintAfterError: 2)
        let job = Task {
            try await PacedJobSender(client: client, options: options)
                .send(Paced.job(labels: 2, quantity: 10), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.paused] })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await printer.printLog.count == 10)
        #expect(!log.contains { $0 == .resumeSent })
        await printer.setPaused(false)
        let result = try await job.value
        #expect(result.total == 20)
        #expect(await printer.printLog == Paced.expectedLog(labels: 2, quantity: 10))
        #expect(!log.contains { $0 == .resumeSent })
        #expect(PacedJobWaitReason.paused.message.hasPrefix("Drucker pausiert – zum Fortsetzen die Pause-Taste"))
    }

    @Test("^PQ > 1: Fortschritt Etikett für Etikett, Papier leer mitten in der Menge")
    func quantityProgress() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(60))
        await printer.scheduleFault(.mediaOut, afterLabels: 4, clearAfter: .milliseconds(100))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 2, quantity: 5), onEvent: log.append)
        #expect(result.total == 10)
        #expect(await printer.printLog == Paced.expectedLog(labels: 2, quantity: 5))
        // Zwischenstände innerhalb eines Formats werden gemeldet.
        #expect(log.progress.contains(2))
        #expect(log.progress.contains(7))
        #expect(log.progress == log.progress.sorted())
    }

    @Test("Abbrechen sendet ~JA und hinterlässt keinen Rest im Drucker")
    func cancel() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30))
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 20), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { (log.progress.last ?? 0) >= 2 })
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        #expect(log.contains { if case .cancelled = $0 { return true } else { return false } })
        #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
        try await Task.sleep(for: .milliseconds(80))
        let printedCount = await printer.printLog.count
        #expect(printedCount < 20)
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.hasSuffix("~JA"))
    }

    @Test("EPL bzw. Drucker ohne ~HS-Antwort: Versand in einem Stück")
    func unpacedFallback() async throws {
        let printer = try await KitTestSupport.makePrinter()
        let flaky = FlakyConnection(printer: printer)
        await flaky.mute(true)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 3), onEvent: log.append)
        #expect(result.paced == false)
        #expect(log.contains { if case .unpaced = $0 { return true } else { return false } })
        #expect(await printer.printLog == Paced.expectedLog(labels: 3))

        let eplClient = await KitTestSupport.makeClient(printer, language: .epl)
        let eplLog = EventLog()
        let epl = try await PacedJobSender(client: eplClient).send(Data("N\nA10,10,0,1,1,1,N,\"X\"\nP1\n".utf8),
                                                                   onEvent: eplLog.append)
        #expect(epl.paced == false)
        #expect(eplLog.contains { if case .unpaced = $0 { return true } else { return false } })
    }

    @Test("Verbindungsabbruch während des Drucks: neu verbinden, nichts doppelt")
    func reconnectWhilePrinting() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(20))
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 6), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { (log.progress.last ?? 0) >= 2 })
        await flaky.breakConnection()
        _ = try await job.value
        #expect(log.contains { if case .connectionLost = $0 { return true } else { return false } })
        #expect(log.contains { $0 == .reconnected })
        #expect(await printer.printLog == Paced.expectedLog(labels: 6))
    }

    @Test("Verbindungsabbruch beim Senden eines Etiketts: erneut senden, genau einmal gedruckt")
    func reconnectWhileSending() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(5))
        let flaky = FlakyConnection(printer: printer)
        await flaky.failWrite(containing: "^FDL3^FS")
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 5), onEvent: log.append)
        #expect(log.contains { $0 == .resending(labels: 1) })
        #expect(await printer.printLog == Paced.expectedLog(labels: 5))
    }

    @Test("Drucker bei „Papier leer“ aus- und eingeschaltet: restliche Exemplare erneut gesendet")
    func powerCycleDuringFault() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(5))
        await printer.scheduleFault(.mediaOut, afterLabels: 2)
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options)
                .send(Paced.job(labels: 1, quantity: 5, prefix: "P"), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.mediaOut] })
        // Neue Rolle, Drucker aus und wieder an: Puffer leer, Verbindung weg.
        await flaky.breakConnection()
        await printer.restartDevice()
        await printer.setMediaOut(false)
        _ = try await job.value
        #expect(log.contains { $0 == .resending(labels: 3) })
        #expect(await printer.printLog == Array(repeating: "P1", count: 5))
    }

    @Test("Nur die Verbindung bricht bei „Papier leer“ ab, Rolle wird währenddessen eingelegt: nichts doppelt")
    func networkDropDuringFault() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(5))
        await printer.scheduleFault(.mediaOut, afterLabels: 2)
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        var options = Paced.options
        options.reconnectDelay = .milliseconds(300)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: options)
                .send(Paced.job(labels: 1, quantity: 5, prefix: "P"), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.mediaOut] })
        // WLAN weg, Drucker bleibt an: Er behält den Puffer und druckt nach dem Einlegen allein weiter.
        await flaky.breakConnection()
        await printer.setMediaOut(false)
        let result = try await job.value
        #expect(await printer.printLog == Array(repeating: "P1", count: 5))
        #expect(!log.contains { if case .resending = $0 { return true } else { return false } })
        #expect(result.uncertain == 0)
        #expect(log.contains { $0 == .reconnected })
    }

    @Test("Drucker mitten in der Menge ohne Fehler aus- und eingeschaltet: Rest erneut gesendet")
    func restartWithoutFault() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(60))
        await printer.setReprintAfterError(false)
        // Das 3. Exemplar bleibt in Arbeit, bis der Neustart kommt – kein Wettlauf zwischen Druckwerk,
        // Sender und Test (vorher: feste Wartezeit, auf langsamen CI-Rechnern 3 statt 2 gedruckt).
        await printer.holdPrinting(atLogCount: 2)
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options)
                .send(Paced.job(labels: 1, quantity: 5, prefix: "P"), onEvent: log.append)
        }
        // Der Sender hat „2 gedruckt, 3 Restexemplare“ gesehen.
        #expect(await Paced.waitUntil(10) { (log.progress.last ?? 0) >= 2 })
        #expect(await printer.printLog.count == 2)
        await flaky.breakConnection()
        await printer.restartDevice()   // hebt auch den Halt auf
        _ = try await job.value
        #expect(log.contains { $0 == .resending(labels: 3) })
        #expect(await printer.printLog == Array(repeating: "P1", count: 5))
        #expect(await printer.reprintsAfterError, "^JZY nach dem Neustart nicht erneut gesetzt")
    }

    @Test("Neustart mitten in ^PQ20,10,0,N: Rest bis zur Pausengrenze, dann mit p = 10 (Pause bleibt nach 10)")
    func restartInsidePauseGroup() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(40))
        await printer.setReprintAfterError(false)
        await printer.holdPrinting(atLogCount: 6)   // das 7. Exemplar bleibt bis zum Neustart in Arbeit
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let data = Data("~SD15\n^XA\n^FO10,10^A0N,30,30^FDP1^FS\n^PQ20,10,0,N\n^XZ\n".utf8)
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(data, onEvent: log.append)
        }
        // Der Sender hat „6 gedruckt, 14 Restexemplare“ gesehen.
        #expect(await Paced.waitUntil(10) { (log.progress.last ?? 0) >= 6 })
        #expect(await printer.printLog.count == 6)
        await flaky.breakConnection()
        await printer.restartDevice()
        _ = try await job.value
        #expect(await printer.printLog == Array(repeating: "P1", count: 20))
        #expect(log.contains { $0 == .resending(labels: 14) })
        // 6 fertig: zuerst 4 bis zur Pausengrenze bei 10, dann die übrigen 10 mit p = 10.
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.contains("^PQ4,4,0,N"), "erster Teil bis zur Grenze fehlt")
        #expect(received.contains("^PQ10,10,0,N"), "Rest mit p = 10 fehlt")
        #expect(!received.contains("^PQ14,10,0,N"), "Rest ungeteilt gesendet – Pause verschoben")
    }

    @Test("Drucker ohne ^HW-Antwort: nach einem Abbruch nichts wiederholen, sondern melden")
    func markerUnsupported() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(5))
        await printer.scheduleFault(.mediaOut, afterLabels: 2)
        let flaky = FlakyConnection(printer: printer)
        await flaky.dropReplies(containing: "bytes free")
        let client = await KitTestSupport.makeClient(flaky)
        var options = Paced.options
        options.reconnectDelay = .milliseconds(300)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: options)
                .send(Paced.job(labels: 1, quantity: 5, prefix: "P"), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.mediaOut] })
        await flaky.breakConnection()
        await printer.setMediaOut(false)
        let result = try await job.value
        #expect(await printer.printLog == Array(repeating: "P1", count: 5))
        #expect(log.contains { $0 == .uncertain(labels: 3) })
        #expect(result.uncertain == 3)
    }
}

@Suite("Neustart-Merker – Befehle und ^HW-Antwort")
struct VolatileMarkerTests {

    @Test("Befehle mit Standard- und eigenen Steuerzeichen")
    func commands() {
        #expect(VolatileMarker.storeCommand("R:LWAPP.GRF", characters: .standard) == "~DGR:LWAPP.GRF,1,1,00\n")
        #expect(VolatileMarker.queryCommand("R:LWAPP.GRF", characters: .standard) == "^XA^HWR:LWAPP.GRF^XZ\n")
        #expect(VolatileMarker.deleteCommand("R:LWAPP.GRF", characters: .standard) == "^XA^IDR:LWAPP.GRF^XZ\n")
        let custom = ControlCharacters(formatPrefix: UInt8(ascii: "!"), controlPrefix: UInt8(ascii: "#"),
                                       delimiter: UInt8(ascii: ";"))
        #expect(VolatileMarker.storeCommand("R:LWAPP.GRF", characters: custom) == "#DGR:LWAPP.GRF;1;1;00\n")
        #expect(VolatileMarker.queryCommand("R:LWAPP.GRF", characters: custom) == "!XA!HWR:LWAPP.GRF!XZ\n")
    }

    @Test("Dateiliste auswerten: Eintrag, nur Kopfzeile, ähnlicher Name, ~HS davor, unvollständig")
    func parsing() {
        let present = Data("\u{02}\r\n- DIR R:LWAPP.GRF\r\n*R:LWAPP.GRF        1\r\n\r\n-  794292 bytes free R:RAM\r\n\u{03}\r\n".utf8)
        #expect(VolatileMarker.listed("R:LWAPP.GRF", in: present) == true)
        #expect(VolatileMarker.replyComplete(present))
        let absent = Data("\u{02}\r\n- DIR R:LWAPP.GRF\r\n\r\n-  794293 bytes free R:RAM\r\n\u{03}".utf8)
        #expect(VolatileMarker.listed("R:LWAPP.GRF", in: absent) == false)
        let similar = Data("\u{02}- DIR R:*.*\r\n*R:LWAPP.GRF2 1\r\n-1 bytes free\u{03}".utf8)
        #expect(VolatileMarker.listed("R:LWAPP.GRF", in: similar) == false)
        let hostStatus = Data("\u{02}030,0,0,0609,000,0,0,0,000,0,0,0\u{03}\r\n".utf8)
        #expect(VolatileMarker.listed("R:LWAPP.GRF", in: hostStatus) == nil)
        #expect(!VolatileMarker.replyComplete(hostStatus))
        #expect(VolatileMarker.listed("R:LWAPP.GRF", in: hostStatus + present) == true)
        #expect(!VolatileMarker.replyComplete(present.prefix(present.count - 4)))
    }

    @Test("Virtueller Drucker: Merker im RAM, nach Neustart weg")
    func virtualPrinter() async throws {
        let printer = try await KitTestSupport.makePrinter()
        let client = await KitTestSupport.makeClient(printer)
        try await client.storeVolatileMarker("R:LWAPP.GRF", characters: .standard)
        #expect(try await client.volatileMarkerExists("R:LWAPP.GRF", characters: .standard, timeout: .seconds(2)) == true)
        await printer.restartDevice()
        #expect(try await client.volatileMarkerExists("R:LWAPP.GRF", characters: .standard, timeout: .seconds(2)) == false)
        try await client.storeVolatileMarker("R:LWAPP.GRF", characters: .standard)
        await client.deleteVolatileMarker("R:LWAPP.GRF", characters: .standard)
        #expect(try await client.volatileMarkerExists("R:LWAPP.GRF", characters: .standard, timeout: .seconds(2)) == false)
    }
}

// MARK: - Nachdruck nach Papier-/Farbbandende

@Suite("PacedJobPlan – Etiketten nachdrucken")
struct PacedJobReprintPlanTests {

    @Test("Etikett → Segment/Exemplar, letzte n Etiketten")
    func locations() {
        let plan = PacedJobPlan.split(Paced.job(labels: 2, quantity: 3))
        #expect(plan.totalLabels == 6)
        #expect(plan.location(ofLabel: 1)! == (0, 0))
        #expect(plan.location(ofLabel: 3)! == (0, 2))
        #expect(plan.location(ofLabel: 4)! == (1, 0))
        #expect(plan.location(ofLabel: 6)! == (1, 2))
        #expect(plan.location(ofLabel: 0) == nil)
        #expect(plan.location(ofLabel: 7) == nil)
        #expect(PacedJobPlan.lastLabels(2, of: 5) == [4, 5])
        #expect(PacedJobPlan.lastLabels(3, of: 2) == [1, 2])
        #expect(PacedJobPlan.lastLabels(1, of: 0) == [])
        #expect(PacedJobPlan.lastLabels(0, of: 9) == [])
    }

    @Test("Nachdruck-Formate: Menge 1, aufeinanderfolgende Exemplare zusammengefasst, Reihenfolge")
    func reprintSegments() {
        let plan = PacedJobPlan.split(Paced.job(labels: 2, quantity: 5))
        // Etiketten 5 (L1, letztes Exemplar), 6 und 7 (L2, erste zwei Exemplare); doppelte/ungültige weg.
        let segments = plan.reprintSegments(forLabels: [7, 5, 6, 6, 99, 0])
        #expect(segments.map(\.quantity) == [1, 2])
        #expect(String(decoding: segments[0].data, as: UTF8.self).contains("^FDL1^FS\n^PQ1\n"))
        #expect(String(decoding: segments[1].data, as: UTF8.self).contains("^FDL2^FS\n^PQ2\n"))
        // Nicht zusammenhängend im selben Format: getrennte Formate.
        #expect(plan.reprintSegments(forLabels: [1, 3]).map(\.quantity) == [1, 1])
        // Einzelnes Etikett zum Anzeigen: Kopf + Format mit Menge 1.
        let label = String(decoding: plan.labelData(8)!, as: UTF8.self)
        #expect(label.hasPrefix("~JA\n~SD15\n"))
        #expect(label.contains("^FDL2^FS\n^PQ1\n^XZ"))
        #expect(plan.labelData(11) == nil)
    }
}

extension EventLog {
    var reprintEvents: [PacedJobEvent] {
        events.filter {
            switch $0 {
            case .reprintSuggested, .reprinting, .reprinted: return true
            default: return false
            }
        }
    }
}

@Suite("PacedJobSender – zusätzlich nachdrucken nach Papier-/Farbbandende")
struct PacedJobReprintTests {

    private func makeTimedPrinter(printTime: Duration = .milliseconds(8),
                                  gated: Bool = false) async throws -> (VirtualPrinter, PrinterClient) {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(printTime)
        await printer.setReprintAfterError(false)
        if gated { await printer.requireStatusQueries(perLabel: 2) }
        let client = await KitTestSupport.makeClient(printer)
        return (printer, client)
    }

    private func options(reprint: Int) -> PacedJobOptions {
        var options = Paced.options
        options.reprintAfterError = reprint
        return options
    }

    @Test("Papier leer, 1 nachdrucken: unterbrochenes Etikett (^JZY), dann das letzte fertige, dann der Rest")
    func mediaOutReprintsLast() async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 3, clearAfter: .milliseconds(150))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 8), onEvent: log.append)
        #expect(result.printed == 8)
        #expect(result.reprinted == 1)
        #expect(Paced.reprintOrders(["L1", "L2", "L3", "L4"], reprint: ["L3"], after: ["L5", "L6", "L7", "L8"])
            .contains(await printer.printLog))
        #expect(log.reprintEvents == [.reprintSuggested(labels: [3], completed: 3, cause: .mediaOut), .reprinting(index: 1, total: 1),
                                      .reprinted(labels: 1)])
        // Der Fortschritt des Auftrags zählt Nachdrucke nicht mit.
        #expect(log.progress == Array(0...8))
    }

    @Test("Farbband leer, 2 nachdrucken – in Auftragsreihenfolge")
    func ribbonOutReprintsTwo() async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(.ribbonOut, afterLabels: 4, clearAfter: .milliseconds(120))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 2))
            .send(Paced.job(labels: 6), onEvent: log.append)
        #expect(result.reprinted == 2)
        #expect(Paced.reprintOrders(["L1", "L2", "L3", "L4", "L5"], reprint: ["L3", "L4"], after: ["L6"])
            .contains(await printer.printLog))
        #expect(log.contains { $0 == .reprinting(index: 1, total: 2) })
        #expect(log.contains { $0 == .reprinting(index: 2, total: 2) })
    }

    @Test("Mehr verlangt als fertig: nur die fertigen; nichts fertig: nichts")
    func fewerCompleted() async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 1, clearAfter: .milliseconds(100))
        let result = try await PacedJobSender(client: client, options: options(reprint: 3))
            .send(Paced.job(labels: 3), onEvent: { _ in })
        #expect(result.reprinted == 1)
        #expect(Paced.reprintOrders(["L1", "L2"], reprint: ["L1"], after: ["L3"]).contains(await printer.printLog))

        let (second, secondClient) = try await makeTimedPrinter(gated: true)
        await second.scheduleFault(.mediaOut, afterLabels: 0, clearAfter: .milliseconds(100))
        let none = try await PacedJobSender(client: secondClient, options: options(reprint: 3))
            .send(Paced.job(labels: 2), onEvent: { _ in })
        #expect(none.reprinted == 0)
        #expect(await second.printLog == ["L1", "L2"])
    }

    @Test("Druckkopf offen allein und „Keins“: kein Nachdruck")
    func noReprintForHeadOpenOrZero() async throws {
        let (printer, client) = try await makeTimedPrinter()
        await printer.scheduleFault(.headOpen, afterLabels: 2, clearAfter: .milliseconds(100))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 2))
            .send(Paced.job(labels: 4), onEvent: log.append)
        #expect(result.reprinted == 0)
        #expect(log.reprintEvents.isEmpty)
        #expect(await printer.printLog == Paced.expectedLog(labels: 4))

        let (zero, zeroClient) = try await makeTimedPrinter()
        await zero.scheduleFault(.mediaOut, afterLabels: 2, clearAfter: .milliseconds(100))
        let zeroLog = EventLog()
        _ = try await PacedJobSender(client: zeroClient, options: options(reprint: 0))
            .send(Paced.job(labels: 4), onEvent: zeroLog.append)
        #expect(zeroLog.reprintEvents.isEmpty)
        #expect(await zero.printLog == Paced.expectedLog(labels: 4))
    }

    @Test("Rolle endet genau mit dem letzten Etikett: warten, dann nachdrucken")
    func rollEndsWithJob() async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 4, clearAfter: .milliseconds(150), betweenLabels: true)
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 4), onEvent: log.append)
        #expect(log.waitReasons == [.mediaOut])
        #expect(result.reprinted == 1)
        #expect(await printer.printLog == ["L1", "L2", "L3", "L4", "L4"])
        #expect(log.events.last == .finished(printed: 4, total: 4))
    }

    /// macOS-CI (Nachdruck L3, L4 statt L4, L5): Die erste `~HS`-Antwort nach dem letzten Format kommt erst,
    /// als es druckt – nie im Puffer gesehen und beim Fehler noch nicht bestätigt. Der Drucker steht; der
    /// Sender fragt weiter, bis es bestätigt ist, und merkt sich erst dann den Stand. Mit 2 Etiketten ist es
    /// das erste wartende Format des Auftrags (noch nicht belegt, dass der Drucker wartende zählt).
    @Test("Rolle endet mit dem Auftrag, Antwort nach dem letzten Format verspätet: die letzten 2 nachdrucken",
          arguments: [5, 2])
    func rollEndsWithJobLateReply(labels: Int) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(20), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: labels, clearAfter: .milliseconds(150), betweenLabels: true)
        await printer.delayStatusReply(afterLabel: "L\(labels)")
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 2))
            .send(Paced.job(labels: labels), onEvent: log.append)
        let names = Paced.expectedLog(labels: labels)
        #expect(result.reprinted == 2)
        #expect(await printer.printLog == names + names.suffix(2))
        #expect(await printer.lateStatusReplies.map(\.formatsInBuffer) == [0])
        #expect(log.reprintEvents.first == .reprintSuggested(labels: [labels - 1, labels], completed: labels,
                                                             cause: .mediaOut))
    }

    /// Papier leer mitten in L2, die erste Antwort nach L2 kam erst, als L2 druckte (L2 ist das erste
    /// wartende Format – noch nicht belegt, dass der Drucker wartende Formate zählt). Druckt noch L1 (ein
    /// Drucker, der L2 nicht zählt) oder schon L2? Offen: L1 nicht vorschlagen (es könnte das unterbrochene
    /// sein) – nie ein falsches Etikett – und melden, dass bis zu 1 Etikett offen ist (wie die WARNING von
    /// `reprint_late_reply_mid_label` im CUPS-Backend).
    @Test("Papier leer im nie im Puffer gesehenen 2. Etikett: offen, welches druckte – nichts Falsches nachdrucken")
    func lateReplyMidLabel() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 1, clearAfter: .milliseconds(150))
        await printer.delayStatusReply(afterLabel: "L2")
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 3), onEvent: log.append)
        #expect(result.reprinted == 0)
        #expect(await printer.printLog == ["L1", "L2", "L3"])
        #expect(await printer.lateStatusReplies.map(\.formatsInBuffer) == [0])
        #expect(log.reprintEvents == [.reprintSuggested(labels: [], completed: 0, cause: .mediaOut)])
        #expect(log.events.filter { if case .reprintUncertain = $0 { return true } else { return false } }
            == [.reprintUncertain(labels: 1, cause: .mediaOut)])
    }

    /// Papier leer mitten in L4, die erste Antwort nach L4 kam erst, als L4 druckte. Der Sender hat schon
    /// gesehen, dass der Drucker wartende Formate zählt – das entscheidet aber nicht, ob L3 fertig ist (ein
    /// Drucker, der L4 erst später verbucht, zeigte dasselbe, während L3 noch druckt). Offen: nichts Falsches
    /// vorschlagen, ``PacedJobEvent/reprintUncertain(labels:cause:)`` melden (früher L3 nachgedruckt – bei
    /// verzögert verbuchten Formaten aber ein nie gedrucktes; wie `reprint_late_reply_after_evidence`).
    @Test("Papier leer im nie im Puffer gesehenen 4. Etikett, Zählen belegt: offen – nichts Falsches nachdrucken")
    func lateReplyAfterEvidence() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 3, clearAfter: .milliseconds(150))
        await printer.delayStatusReply(afterLabel: "L4")
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 5), onEvent: log.append)
        #expect(result.reprinted == 0)
        #expect(await printer.printLog == Paced.expectedLog(labels: 5))
        #expect(await printer.lateStatusReplies.map(\.formatsInBuffer) == [0])
        #expect(await printer.maxWaitingFormats == 1, "wartendes Format nie im Puffer – der Fall prüfte nichts")
        #expect(log.reprintEvents == [.reprintSuggested(labels: [], completed: 2, cause: .mediaOut)])
        #expect(log.events.filter { if case .reprintUncertain = $0 { return true } else { return false } }
            == [.reprintUncertain(labels: 1, cause: .mediaOut)])
    }

    /// Ein Drucker, der wartende Formate nicht zählt: Papier leer mitten im Etikett nach `faultAfter`. Solange
    /// der Vorauslauf an ist, bleibt offen, ob das ältere oder das jüngere Format druckte – vorgeschlagen und
    /// nachgedruckt werden nur Etiketten, die sicher zu den letzten `setting` vor dem Fehler gehören (früher
    /// z. B. L2, L3 statt L1, L2; wie `not_counted_reprint_*` im CUPS-Backend).
    @Test("Drucker zählt wartende Formate nicht, Papier leer: nie ein falsches Etikett nachdrucken",
          arguments: [(0, 1), (2, 2)])
    func notCountedReprint(faultAfter: Int, setting: Int) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(60))
        await printer.setCountsWaitingFormats(false)
        await printer.scheduleFault(.mediaOut, afterLabels: faultAfter, clearAfter: .milliseconds(150))
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: setting))
            .send(Paced.job(labels: 5), onEvent: log.append)
        #expect(result.printed == 5)
        let printed = await printer.printLog
        #expect(Set(printed) == Set(Paced.expectedLog(labels: 5)))
        let allowed = Array(Paced.expectedLog(labels: max(1, faultAfter)).prefix(faultAfter).suffix(setting))
        let reprinted = Dictionary(grouping: printed, by: { $0 }).flatMap { name, copies in
            Array(repeating: name, count: copies.count - 1)
        }
        #expect(reprinted.allSatisfy { allowed.contains($0) } && Set(reprinted).count == reprinted.count,
                "nachgedruckt \(reprinted), erlaubt nur \(allowed)")
        if case .reprintSuggested(let labels, _, _) = log.reprintEvents.first {
            #expect(labels.allSatisfy { (faultAfter - setting + 1...max(faultAfter, 1)).contains($0) && $0 <= faultAfter })
        }
    }

    @Test("Fehler zwischen zwei Etiketten (Klebestreifen, von selbst behoben): einmal nachdrucken")
    func transientBetweenLabels() async throws {
        let (printer, client) = try await makeTimedPrinter(gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 2, clearAfter: .milliseconds(60), betweenLabels: true)
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 4), onEvent: log.append)
        #expect(result.reprinted == 1)
        #expect(Paced.reprintOrders(["L1", "L2"], reprint: ["L2"], after: ["L3", "L4"]).contains(await printer.printLog))
        #expect(log.reprintEvents.filter { if case .reprinted = $0 { return true } else { return false } }.count == 1)
    }

    @Test("Auswahl während des Fehlers ersetzt den Vorschlag; leere Auswahl druckt nichts nach")
    func userChoice() async throws {
        for selection in [[1, 3], []] {
            let (printer, client) = try await makeTimedPrinter(gated: true)
            await printer.scheduleFault(.mediaOut, afterLabels: 3)
            let choice = PacedJobReprintChoice()
            let log = EventLog()
            let job = Task {
                try await PacedJobSender(client: client, options: options(reprint: 1))
                    .send(Paced.job(labels: 5), reprintChoice: choice, onEvent: log.append)
            }
            #expect(await Paced.waitUntil { log.contains { $0 == .reprintSuggested(labels: [3], completed: 3, cause: .mediaOut) } })
            choice.select(selection)
            await printer.setMediaOut(false)
            let result = try await job.value
            #expect(result.reprinted == selection.count)
            #expect(Paced.reprintOrders(["L1", "L2", "L3", "L4"], reprint: selection.map { "L\($0)" }, after: ["L5"])
                .contains(await printer.printLog))
            #expect(choice.selection == nil)
        }
    }

    @Test("^PQ-Menge: Nachdruck als dasselbe Format mit angepasster Menge")
    func quantityBatch() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(10), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 7, clearAfter: .milliseconds(120))
        let result = try await PacedJobSender(client: client, options: options(reprint: 3))
            .send(Paced.job(labels: 2, quantity: 5), onEvent: { _ in })
        #expect(result.printed == 10)
        #expect(result.reprinted == 3)
        // L1 ×5, L2 ×2, Fehler im 3. L2 (druckt der Drucker mit ^JZY erneut), Rest der Menge, dann
        // Nachdruck der Etiketten 5–7 (L1, L2, L2).
        #expect(await printer.printLog == Array(repeating: "L1", count: 5) + Array(repeating: "L2", count: 5)
                + ["L1", "L2", "L2"])
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.contains("^FDL2^FS\n^PQ2\n^XZ"))
    }

    @Test("Papier leer in ^PQ20,10,0,N, 2 nachdrucken: Nachdruck als ^PQ2 (keine zusätzliche Pause)")
    func reprintInsidePauseGroup() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(5), gated: true)
        await printer.scheduleFault(.mediaOut, afterLabels: 13, clearAfter: .milliseconds(120))
        let data = Data("~SD15\n^XA\n^FO10,10^A0N,30,30^FDA^FS\n^PQ20,10,0,N\n^XZ\n^XA\n^FO10,10^A0N,30,30^FDB^FS\n^PQ5\n^XZ\n".utf8)
        let result = try await PacedJobSender(client: client, options: options(reprint: 2))
            .send(data, onEvent: { _ in })
        #expect(result.printed == 25)
        #expect(result.reprinted == 2)
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.contains("^FDA^FS\n^PQ2\n^XZ"))
        #expect(!received.contains("^PQ2,10,0,N"))
    }

    @Test("Abbruch während „Papier leer“: kein Nachdruck")
    func cancelNeverReprints() async throws {
        let (printer, client) = try await makeTimedPrinter()
        await printer.scheduleFault(.mediaOut, afterLabels: 2)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: options(reprint: 2))
                .send(Paced.job(labels: 5), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { log.waitReasons == [.mediaOut] })
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        await printer.setMediaOut(false)
        try await Task.sleep(for: .milliseconds(80))
        #expect(await printer.printLog == ["L1", "L2"])
        #expect(!log.contains { if case .reprinting = $0 { return true } else { return false } })
    }
}

// MARK: - Nachdruck: Sensor verzögert, Kopf offen + Papier leer, Uhr

/// Löst „Papier leer“ aus, sobald nach `afterLog` gedruckten Etiketten bei leerem Drucker die `nth`-te
/// `~HS`-Abfrage gesendet wird – der Sensor meldet das Rollenende erst nach dem fertigen Etikett.
private actor SensorDelayConnection: PrinterConnection {
    nonisolated let descriptor: ConnectionDescriptor
    let printer: VirtualPrinter
    let afterLog: Int
    let nth: Int
    private var seen = 0
    private(set) var fired = false

    init(printer: VirtualPrinter, afterLog: Int, nth: Int) {
        self.printer = printer
        self.descriptor = printer.descriptor
        self.afterLog = afterLog
        self.nth = nth
    }

    var isOpen: Bool { true }
    func open() async throws { try await printer.open() }
    func close() async {}

    func write(_ data: Data) async throws {
        if !fired, String(decoding: data, as: UTF8.self).contains("~HS"), await printer.printLog.count == afterLog,
           await !printer.isPrintingOrQueued {
            seen += 1
            if seen == nth {
                fired = true
                await printer.setMediaOut(true)
                let printer = self.printer
                Task {
                    try? await Task.sleep(for: .milliseconds(80))
                    await printer.setMediaOut(false)
                }
            }
        }
        try await printer.write(data)
    }

    func read(timeout: Duration) async throws -> Data { try await printer.read(timeout: timeout) }
}

@Suite("PacedJobSender – Nachdruck wie das CUPS-Backend")
struct PacedJobReprintParityTests {

    private func options(reprint: Int) -> PacedJobOptions {
        var options = Paced.options
        options.reprintAfterError = reprint
        return options
    }

    @Test("Papier leer erst nach dem fertigen Format gemeldet: Nachdruck vor dem nächsten Etikett")
    func delayedSensorReprintsBeforeNextLabel() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(8))
        await printer.setReprintAfterError(false)
        await printer.requireStatusQueries(perLabel: 2)   // erst fertig, wenn der Sender es druckend sah
        // Die erste Abfrage nach dem fertigen Format meldet „Papier leer“ (zugleich „fertig“).
        let connection = SensorDelayConnection(printer: printer, afterLog: 2, nth: 1)
        let client = await KitTestSupport.makeClient(connection)
        // Ohne Vorauslauf: Nur dann ist der Drucker nach dem 2. Etikett leer (mit Vorauslauf wartet L3
        // schon im Puffer, und ein Papierende danach unterbricht L3 – wie oben).
        var options = options(reprint: 1)
        options.lookahead = false
        let result = try await PacedJobSender(client: client, options: options)
            .send(Paced.job(labels: 4), onEvent: { _ in })
        #expect(await connection.fired)
        #expect(result.reprinted == 1)
        #expect(await printer.printLog == ["L1", "L2", "L2", "L3", "L4"])
    }

    @Test("Rolle endet mit dem letzten Etikett, Sensor meldet es eine Abfrage später: trotzdem nachdrucken")
    func delayedSensorAtEnd() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(8))
        await printer.setReprintAfterError(false)
        await printer.requireStatusQueries(perLabel: 2)   // erst fertig, wenn der Sender es druckend sah
        let connection = SensorDelayConnection(printer: printer, afterLog: 3, nth: 2)
        let client = await KitTestSupport.makeClient(connection)
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options(reprint: 1))
            .send(Paced.job(labels: 3), onEvent: log.append)
        #expect(await connection.fired)
        #expect(result.reprinted == 1)
        #expect(await printer.printLog == ["L1", "L2", "L3", "L3"])
        #expect(log.events.last == .finished(printed: 3, total: 3))
    }

    @Test("Kopf offen und Papier leer zugleich: Nachdruck (Merker zählen, nicht der vorrangige Grund)")
    func headOpenWithMediaOut() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(30))
        await printer.setReprintAfterError(false)
        await printer.requireStatusQueries(perLabel: 2)   // erst fertig, wenn der Sender es druckend sah
        let client = await KitTestSupport.makeClient(printer)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: options(reprint: 1))
                .send(Paced.job(labels: 5), onEvent: log.append)
        }
        #expect(await Paced.waitUntil { (log.progress.last ?? 0) >= 2 })
        await printer.setHeadOpen(true)
        await printer.setMediaOut(true)
        #expect(await Paced.waitUntil { log.waitReasons.contains(.headOpen) })
        await printer.setMediaOut(false)
        await printer.setHeadOpen(false)
        let result = try await job.value
        #expect(result.reprinted == 1)
        #expect(log.reprintEvents.contains {
            if case .reprintSuggested(_, _, let cause) = $0 { return cause == .mediaOut } else { return false }
        })
        #expect(await printer.printLog.count == 6)
    }

    @Test("Merker: Papier/Farbband (Thermotransfer) ⇒ Nachdruck, Kopf offen allein ⇒ keiner")
    func reprintFaultFlags() throws {
        var status = HostStatus()
        #expect(PacedJobWaitReason.reprintFault(in: status) == nil)
        status.headOpen = true
        #expect(PacedJobWaitReason.reprintFault(in: status) == nil)
        status.paperOut = true
        #expect(PacedJobWaitReason.reason(for: status) == .headOpen)
        #expect(PacedJobWaitReason.reprintFault(in: status) == .mediaOut)
        status.paperOut = false
        status.ribbonOut = true
        status.thermalTransferMode = false
        #expect(PacedJobWaitReason.reprintFault(in: status) == nil)
        status.thermalTransferMode = true
        #expect(PacedJobWaitReason.reprintFault(in: status) == .ribbonOut)
    }

    @Test("Nachdruck ohne veraltete Uhrzeit (^ST) und ohne Kalibrieren (~JC)")
    func reprintWithoutStaleClock() throws {
        let zpl = "~JA\n~SD15\n~JC\n^XA^ST11,13,2026,10,00,00,M^XZ\n^XA^FO10,10^FDL1^FS^PQ2^XZ\n"
            + "^XA^ST11,13,2026,10,00,01,M^XZ\n^XA^FO10,10^FDL2^FS^XZ\n"
        let plan = PacedJobPlan.split(Data(zpl.utf8))
        let segments = plan.reprintSegments(forLabels: [2, 3])
        let texts = segments.map { String(decoding: $0.data, as: UTF8.self) }
        #expect(texts == ["^XA^FO10,10^FDL1^FS^PQ1^XZ", "\n^XA^FO10,10^FDL2^FS^XZ"])
        // ^PQ-Bereich nach dem Entfernen weiterhin richtig.
        let regrouped = PacedJobPlan.split(Data(("^XA^ST11,13,2026,10,00,00,M^XZ\n^XA^FDX^FS^PQ5^XZ").utf8))
            .reprintSegments(forLabels: [2, 3, 4])
        #expect(regrouped.map { String(decoding: $0.data, as: UTF8.self) } == ["^XA^FDX^FS^PQ3^XZ"])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lwjournal-st-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try #require(try PrintJournal.record(Data(zpl.utf8), queue: "Q", jobID: "1", title: "t", user: "u",
                                                         printerURI: "x", printed: 3, status: .completed, in: root))
        let job = try entry.load()
        let data = String(decoding: try #require(job.reprintData(labels: [3])), as: UTF8.self)
        #expect(!data.contains("^ST"))
        #expect(!data.contains("~JC"))
        #expect(!data.contains("~JA"))
        #expect(data.contains("~SD15"))
        #expect(data.contains("^FDL2^FS"))
        // Mit „RTC aktualisieren“: frische Uhrzeit vorab.
        let utc = TimeZone(identifier: "UTC")!
        let fresh = String(decoding: try #require(job.reprintData(labels: [3], clock: Date(timeIntervalSince1970: 0),
                                                                   timeZone: utc)), as: UTF8.self)
        #expect(fresh.contains("^XA^ST01,01,1970,00,00,00,M^XZ\n"))
        #expect(fresh.components(separatedBy: "^ST").count == 2)
    }
}

// MARK: - Vorauslauf

@Suite("PacedJobSender – Vorauslauf (eins druckt, eins wartet)")
struct PacedJobLookaheadTests {

    /// `gated`: ``VirtualPrinter/requireStatusQueries(perLabel:)`` – ein Etikett wird erst fertig, wenn der
    /// Sender es druckend sehen konnte: Vorschübe an die Abreißkante nur, wenn er ein Format zurückhält,
    /// nicht weil der überlastete Thread-Pool im parallelen Testlauf ihn zu spät fragen lässt.
    private func makeTimedPrinter(printTime: Duration, gated: Bool = false) async throws -> (VirtualPrinter, PrinterClient) {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(printTime)
        await printer.setReprintAfterError(false)
        if gated { await printer.requireStatusQueries(perLabel: 2) }
        let client = await KitTestSupport.makeClient(printer)
        return (printer, client)
    }

    private func status(_ formats: Int, _ remaining: Int) -> HostStatus {
        var status = HostStatus()
        status.formatsInReceiveBuffer = formats
        status.labelsRemainingInBatch = remaining
        return status
    }

    private func sent(_ quantity: Int, started: Bool = false, remaining: Int? = nil) -> PacedFlightState {
        var state = PacedFlightState(quantity: quantity)
        if started {
            state.started = true
            state.fresh = false
        }
        if let remaining { state.remaining = remaining }
        return state
    }

    @Test("Formate im Drucker aus ~HS – wie lwb_flights_apply/_slot im CUPS-Backend")
    func flightStates() {
        // Jede Antwort 100 ms nach der vorigen; „leer“ muss 100 ms bestätigt sein (zwei Antworten).
        let start = ContinuousClock.now
        var tick = 0
        func apply(_ flights: inout [PacedFlightState], _ status: HostStatus) -> Int {
            tick += 1
            return PacedFlightState.apply(&flights, status: status, now: start + .milliseconds(100 * tick),
                                          idleConfirm: .milliseconds(100))
        }

        // Ein Format, noch nicht gezählt: die erste „leer“-Antwort gilt nicht (frisch), dann zwei in Folge.
        var one = [sent(1)]
        #expect(apply(&one, status(0, 0)) == 0)
        #expect(!one[0].fresh)
        #expect(apply(&one, status(0, 0)) == 0)
        #expect(apply(&one, status(0, 0)) == 1)

        // Im Puffer gesehen, dann „leer“ (in Vorbereitung), dann druckt es: kein vorzeitiges „fertig“.
        var rendering = [sent(2)]
        #expect(apply(&rendering, status(1, 0)) == 0)
        #expect(apply(&rendering, status(0, 0)) == 0)
        #expect(rendering[0].idleSeen == 1)
        #expect(apply(&rendering, status(0, 2)) == 0)
        #expect(rendering[0].started && rendering[0].idleSeen == 0)
        #expect(apply(&rendering, status(0, 0)) == 1)

        // Die zwei „leer“-Antworten müssen idleConfirm auseinanderliegen (15 ms Abstand, 30 ms nötig).
        var quick = [sent(1)]
        quick[0].queued = true
        quick[0].fresh = false
        #expect(PacedFlightState.apply(&quick, status: status(0, 0), now: start, idleConfirm: .milliseconds(30)) == 0)
        #expect(PacedFlightState.apply(&quick, status: status(0, 0), now: start + .milliseconds(15),
                                       idleConfirm: .milliseconds(30)) == 0)
        #expect(PacedFlightState.apply(&quick, status: status(0, 0), now: start + .milliseconds(30),
                                       idleConfirm: .milliseconds(30)) == 1)

        // Wartet, beginnt, druckt: Platz für das nächste, sobald es druckt und nichts wartet.
        var batch = [sent(3)]
        #expect(apply(&batch, status(1, 0)) == 0)
        #expect(batch[0].queued && !batch[0].started)
        #expect(!PacedFlightState.slot(batch, status: status(1, 0)))
        #expect(apply(&batch, status(0, 3)) == 0)
        #expect(batch[0].started && batch[0].printed == 0)
        #expect(PacedFlightState.slot(batch, status: status(0, 3)))
        #expect(apply(&batch, status(0, 2)) == 0)
        #expect(batch[0].printed == 1)
        #expect(PacedFlightState.slot([], status: status(0, 0)))
        #expect(!PacedFlightState.slot([], status: status(1, 0)))

        // Zwei: das jüngere wartet, dann beginnt es – das ältere ist fertig; zwei sind voll.
        var two = [sent(1, started: true), sent(1)]
        #expect(!PacedFlightState.slot(two, status: status(1, 1)))
        #expect(apply(&two, status(1, 1)) == 0)
        #expect(two[1].queued && !two[1].fresh)
        #expect(apply(&two, status(0, 1)) == 1)
        #expect(two[1].started && two[1].remaining == 1)

        // Das jüngere nie im Puffer gesehen, „Puffer leer, Rest 1“: offen, auch nach der ersten Antwort
        // (Drucker, der das wartende Format nicht zählt); der Rest des älteren bleibt.
        var unseen = [sent(1, started: true), sent(1)]
        #expect(apply(&unseen, status(0, 1)) == 0)
        #expect(!unseen[1].started && !unseen[1].fresh)
        #expect(apply(&unseen, status(0, 1)) == 0)
        #expect(!unseen[1].started && unseen[0].remaining == 1)
        #expect(apply(&unseen, status(0, 0)) == 1)
        #expect(unseen[1].idleSeen == 1)
        var unseenRest = [unseen[1]]
        #expect(apply(&unseenRest, status(0, 0)) == 1)

        // Rest größer als der des älteren: das jüngere (^PQ5) hat sicher begonnen.
        var larger = [sent(2, started: true, remaining: 1), sent(5)]
        #expect(apply(&larger, status(0, 5)) == 1)
        #expect(larger[1].started && larger[1].remaining == 5)

        // Kein Rest, das jüngere war gezählt: das ältere fertig, das jüngere erst mit der nächsten
        // „leer“-Antwort (dazwischen kann es vorbereitet werden und doch noch drucken).
        var queuedTail = sent(1)
        queuedTail.queued = true
        queuedTail.fresh = false
        var both = [sent(1, started: true), queuedTail]
        #expect(apply(&both, status(0, 0)) == 1)
        var tail = [both[1]]
        let pending = tail
        #expect(apply(&tail, status(0, 0)) == 1)
        tail = pending
        #expect(apply(&tail, status(0, 1)) == 0)
        #expect(tail[0].started)
        // Mit frischem jüngeren: zwei weitere „leer“-Antworten.
        var freshTail = [sent(1, started: true), sent(1)]
        #expect(apply(&freshTail, status(0, 0)) == 1)
        var rest = [freshTail[1]]
        #expect(apply(&rest, status(0, 0)) == 0)
        #expect(apply(&rest, status(0, 0)) == 1)

        // Papier leer mitten im älteren (^PQ5, 2 fertig), das jüngere wartet: nichts fertig, 2 gedruckt.
        var fault = [sent(5, started: true, remaining: 4), sent(1)]
        var paperOut = status(1, 3)
        paperOut.paperOut = true
        #expect(apply(&fault, paperOut) == 0)
        #expect(fault[0].printed == 2 && fault[1].queued)
        paperOut = status(1, 0)
        paperOut.paperOut = true
        #expect(apply(&fault, paperOut) == 1)
    }

    @Test("Verspätete Antworten: Beleg „zählt wartende Formate“ und der offene Fall – wie lwb_flights_update")
    func flightStatesWaitingCounted() {
        let start = ContinuousClock.now
        var tick = 0
        func update(_ flights: inout [PacedFlightState], _ status: HostStatus, _ counted: inout Bool) -> Int {
            tick += 1
            return PacedFlightState.apply(&flights, status: status, now: start + .milliseconds(100 * tick),
                                          idleConfirm: .milliseconds(100), waitingCounted: &counted)
        }
        var counted = false

        // Ohne Beleg bleibt der Fall offen (Einzeletiketten: Rest 1 kann zu beiden gehören).
        var open = [sent(1, started: true), sent(1)]
        #expect(update(&open, status(0, 1), &counted) == 0)
        #expect(!counted && !open[1].started)
        #expect(PacedFlightState.openPair(open, status: status(0, 1)))
        #expect(!PacedFlightState.slot(open, status: status(0, 1)))

        // Beleg: das jüngere wartet im Puffer, während das ältere druckt.
        var seen = [sent(1, started: true), sent(1)]
        #expect(update(&seen, status(1, 1), &counted) == 0)
        #expect(counted && seen[1].queued)
        #expect(!PacedFlightState.openPair(seen, status: status(1, 1)))
        // Rest 0 mit Puffer > 0 (zwischen zwei Formaten) belegt nichts; mit Einstellungen davor auch nicht.
        var between = false
        var gap = [sent(1, started: true), sent(1)]
        #expect(update(&gap, status(1, 0), &between) == 1)
        #expect(!between)
        var settings = [sent(1, started: true), sent(1)]
        settings[1].withSettings = true
        #expect(update(&settings, status(1, 1), &between) == 0)
        #expect(!between && settings[1].queued)

        // Belegt, aber das jüngere nie im Puffer gesehen und „Puffer leer, Rest 1“ – auch nach mehreren
        // Antworten: Der Beleg entscheidet das nicht. Ein Drucker, der ein gerade empfangenes Format erst nach
        // einer Weile verbucht (länger als eine Abfrage), zeigt das, während das ältere noch druckt; „fertig“
        // gäbe Platz für ein drittes Format (früher drei bis fünf im Drucker, falscher Nachdruck). Offen.
        var lagging = [sent(1, started: true), sent(1)]
        for _ in 0..<4 {
            #expect(update(&lagging, status(0, 1), &counted) == 0)
            #expect(!lagging[1].started && !lagging[1].fresh)
            #expect(PacedFlightState.openPair(lagging, status: status(0, 1)))
            #expect(!PacedFlightState.slot(lagging, status: status(0, 1)))
        }
        #expect(counted)
        // Verbucht: das jüngere wartet (das ältere druckte also noch), dann verlässt es den Puffer – direkt.
        #expect(update(&lagging, status(1, 1), &counted) == 0)
        #expect(lagging[1].queued)
        #expect(update(&lagging, status(0, 1), &counted) == 1)
        #expect(lagging[1].started && PacedFlightState.slot([lagging[1]], status: status(0, 1)))
        // Verspätete Antwort (das ältere ist fertig, das jüngere druckt): ebenso offen, bis eine Antwort es
        // direkt zeigt – hier „kein Rest“ (das ältere fertig, das jüngere danach wie ein einzelnes bestätigt).
        var late = [sent(1, started: true), sent(1)]
        #expect(update(&late, status(0, 1), &counted) == 0)
        #expect(update(&late, status(0, 1), &counted) == 0)
        #expect(update(&late, status(0, 0), &counted) == 1)
        #expect(late[1].idleSeen == 1)
        // Mit ^PQ: das jüngere (^PQ3) hat schon eines gedruckt, Rest 2 ≤ Rest des älteren (3) – offen; das
        // ältere rechnet mit Rest 2 (nie zu viel gedruckt). Danach wieder mehr Rest (2 → 3): Ein Rest wächst
        // nie – ein neues Format hat begonnen, das jüngere.
        var batch = [sent(5, started: true, remaining: 3), sent(3)]
        #expect(update(&batch, status(0, 2), &counted) == 0)
        #expect(update(&batch, status(0, 2), &counted) == 0)
        #expect(PacedFlightState.openPair(batch, status: status(0, 2)) && batch[0].printed == 3)
        #expect(update(&batch, status(0, 3), &counted) == 1)
        #expect(batch[1].started && batch[1].printed == 0)
        // Im Puffer gesehen, dann nicht mehr, Rest kleiner als die Menge des jüngeren: eine verspätete Antwort –
        // oder ein Drucker, der das wartende an einer Etikettengrenze des älteren schon vorbereitet, während das
        // ältere weiterdruckt. Offen (früher genügte „im Puffer gesehen“). Volle Menge ≥ queuedRest belegt den
        // Beginn (wie test_flights_waiting_counted).
        var prepared = [sent(3, started: true), sent(3)]
        #expect(update(&prepared, status(1, 3), &counted) == 0)
        #expect(prepared[1].queued && prepared[1].queuedRest == 3)
        #expect(update(&prepared, status(0, 2), &counted) == 0)
        #expect(!prepared[1].started && PacedFlightState.openPair(prepared, status: status(0, 2)))
        #expect(!PacedFlightState.slot(prepared, status: status(0, 2)) && prepared[0].printed == 1)
        #expect(update(&prepared, status(0, 3), &counted) == 1)
        #expect(prepared[1].started && prepared[1].remaining == 3)
        // Gemischte Mengen: ^PQ2 hinter ^PQ5 (beim letzten Sehen noch 3): Rest 2 ist nicht sicher seiner – offen;
        // ein späterer größerer Rest (1 → 2) belegt den Beginn.
        var mixed = [sent(5, started: true, remaining: 4), sent(2)]
        #expect(update(&mixed, status(1, 3), &counted) == 0)
        #expect(update(&mixed, status(0, 2), &counted) == 0)
        #expect(PacedFlightState.openPair(mixed, status: status(0, 2)) && mixed[0].remaining == 2)
        #expect(update(&mixed, status(0, 1), &counted) == 0)
        #expect(update(&mixed, status(0, 2), &counted) == 1)
        #expect(mixed[1].started)
        // ^PQ1: Rest 1 = volle Menge ≥ queuedRest 1 – Beginn belegt, der Vorauslauf von Einzeletiketten bleibt.
        var singles = [sent(1, started: true), sent(1)]
        #expect(update(&singles, status(1, 1), &counted) == 0)
        #expect(update(&singles, status(0, 1), &counted) == 1)
        #expect(singles[1].started)
        // Nach einem Verbindungsabbruch nicht gezeigt, dass das jüngere ankam: nicht auflösen.
        var doubtful = [sent(1, started: true), sent(1)]
        doubtful[1].unconfirmed = true
        #expect(update(&doubtful, status(0, 1), &counted) == 0)
        #expect(PacedFlightState.openPair(doubtful, status: status(0, 1)))

        // Zu bestätigen: Puffer leer, kein Rest, ein Format im Drucker.
        #expect(PacedFlightState.settling(count: 1, status: status(0, 0)))
        #expect(!PacedFlightState.settling(count: 0, status: status(0, 0)))
        #expect(!PacedFlightState.settling(count: 1, status: status(1, 0)))
        #expect(!PacedFlightState.settling(count: 1, status: status(0, 1)))
        // Papier leer genau nach dem jüngeren (nie gesehen): das ältere fertig, das jüngere wird bei
        // stehendem Drucker nach idleConfirm bestätigt.
        var tail = [sent(1, started: true), sent(1)]
        tail[1].fresh = false
        var paperOut = status(0, 0)
        paperOut.paperOut = true
        var none = false
        #expect(PacedFlightState.apply(&tail, status: paperOut, now: start, idleConfirm: .milliseconds(100),
                                       waitingCounted: &none) == 1)
        var last = [tail[1]]
        #expect(PacedFlightState.apply(&last, status: paperOut, now: start + .milliseconds(50),
                                       idleConfirm: .milliseconds(100)) == 0)
        #expect(PacedFlightState.apply(&last, status: paperOut, now: start + .milliseconds(100),
                                       idleConfirm: .milliseconds(100)) == 1)

        // Offen nur, solange der Rest zum jüngeren gehören kann (≤ seiner Menge); mehr Rest gehört dem
        // älteren und wird übernommen.
        var pair = [sent(3, started: true), sent(2)]
        pair[1].fresh = false
        #expect(PacedFlightState.openPair(pair, status: status(0, 2)))
        #expect(!PacedFlightState.openPair(pair, status: status(0, 3)))
        var single = [sent(3, started: true), sent(1)]
        #expect(PacedFlightState.apply(&single, status: status(0, 2)) == 0)
        #expect(single[0].remaining == 2 && !PacedFlightState.openPair(single, status: status(0, 2)))

        // Nachdruck bei offenem Paar: nur, was in beiden Fällen zu den letzten gehört (lwb_reprint_certain).
        #expect(PacedFlightState.certainReprint(low: 5, high: 5, setting: 2) == 2)
        #expect(PacedFlightState.certainReprint(low: 1, high: 1, setting: 3) == 1)
        #expect(PacedFlightState.certainReprint(low: 2, high: 3, setting: 2) == 1)
        #expect(PacedFlightState.certainReprint(low: 0, high: 1, setting: 1) == 0)
        #expect(PacedFlightState.certainReprint(low: 4, high: 5, setting: 1) == 0)
        #expect(PacedFlightState.certainReprint(low: 4, high: 6, setting: 5) == 3)
        #expect(PacedFlightState.certainReprint(low: 3, high: 2, setting: 2) == 2)
    }

    /// Simulation in Millisekunden-Schritten (wie `test_flights_count_lag_sim` im CUPS-Backend): ein Drucker
    /// mit Zählverzögerung (ein empfangenes Format zählt erst `lagMs` später im Puffer und kann erst dann
    /// beginnen) bzw. einer, der wartende Formate nicht zählt, gegen dieselbe Schleife wie
    /// `waitForSlot` (Abfrage, ``PacedFlightState/apply(_:status:now:idleConfirm:waitingCounted:)``, nach dem
    /// Senden sofort wieder fragen, sonst `pollMs` warten). Bei jeder Antwort: Ohne offenes Paar sind genau die
    /// gemeldeten Etiketten gedruckt; bei offenem Paar bzw. zu bestätigendem Format liegt die Wahrheit zwischen
    /// dem sicheren Stand (Grenze des Nachdrucks, ``PacedFlightState/certainReprint(low:high:setting:)``) und
    /// dem höchsten möglichen – daraus folgen Nachdruck und Neustart. Nie mehr als zwei Formate im Drucker.
    private struct LagSimulation {
        var labelMs = 300
        var pollMs = 100
        var rttMs = 10
        var lagMs = 0
        var quantity = 1
        var formats = 20
        var countsWaiting = true
        /// Zeigt ein wartendes Format im Puffer, nimmt es aber an der nächsten Etikettengrenze des druckenden
        /// heraus (bereitet es vor), während jenes weiterdruckt (^PQ > 1).
        var preparesAtBoundary = false
        var proven = false
        var lateMs = 0
        var lateFormat = -1
        var idleConfirmMs = 200

        struct Result {
            var maxInPrinter = 0
            var advances = 0
            var printed = 0
            var counted = 0
            var accountingErrors = 0
            var openReplies = 0
        }

        func run() -> Result {
            var result = Result()
            var queue: [(quantity: Int, countedAt: Int, prepared: Bool)] = []
            var printing = false
            var batchRemaining = 0
            var labelEnd = 0
            var t = 0
            func advance(to until: Int) {
                while t < until {
                    if printing && t >= labelEnd {
                        batchRemaining -= 1
                        result.printed += 1
                        if batchRemaining > 0 {
                            labelEnd = t + labelMs
                            if preparesAtBoundary {
                                for index in queue.indices where t >= queue[index].countedAt {
                                    queue[index].prepared = true
                                }
                            }
                        } else {
                            printing = false
                            if queue.isEmpty { result.advances += 1 }
                        }
                    }
                    if !printing, let first = queue.first, t >= first.countedAt {
                        printing = true
                        batchRemaining = first.quantity
                        labelEnd = t + labelMs
                        queue.removeFirst()
                    }
                    t += 1
                }
            }
            let start = ContinuousClock.now
            var flights: [PacedFlightState] = []
            var next = 0
            var repliesSinceSend = 0
            var lastSent = -1
            var counted = proven
            var doneLabels = 0
            while t < 1_000_000 {
                let late = lateMs > 0 && lastSent == lateFormat && repliesSinceSend == 1 ? lateMs : 0
                let generated = t + rttMs / 2 + late
                advance(to: generated)
                var status = HostStatus()
                status.formatsInReceiveBuffer = !countsWaiting && printing
                    ? 0 : queue.filter { t >= $0.countedAt && !(printing && $0.prepared) }.count
                status.labelsRemainingInBatch = printing ? batchRemaining : 0
                let truth = result.printed
                advance(to: generated + rttMs - rttMs / 2)
                repliesSinceSend += 1
                let done = PacedFlightState.apply(&flights, status: status, now: start + .milliseconds(t),
                                                  idleConfirm: .milliseconds(idleConfirmMs), waitingCounted: &counted)
                let rest = Array(flights.dropFirst(done))
                var low = doneLabels + flights.prefix(done).reduce(0) { $0 + $1.quantity }
                    + rest.reduce(0) { $0 + $1.printed }
                var high = low
                if rest.count == 2 && PacedFlightState.openPair(rest, status: status) {
                    let remaining = status.labelsRemainingInBatch
                    low = doneLabels + rest[0].quantity - min(remaining, rest[0].quantity)
                    high = doneLabels + rest[0].quantity + rest[1].quantity - remaining
                    result.openReplies += 1
                } else if PacedFlightState.settling(count: rest.count, status: status) {
                    high += rest.reduce(0) { $0 + $1.quantity - $1.printed }
                }
                if truth < low || truth > high { result.accountingErrors += 1 }
                for _ in 0..<done { doneLabels += flights.removeFirst().quantity }
                if next >= formats, flights.isEmpty, !printing, queue.isEmpty { break }
                if next < formats, queue.count < 32, PacedFlightState.slot(flights, status: status) {
                    advance(to: t + 1)
                    queue.append((quantity, t + lagMs, false))
                    result.maxInPrinter = max(result.maxInPrinter, queue.count + (printing ? 1 : 0))
                    flights.append(PacedFlightState(quantity: quantity))
                    lastSent = next
                    next += 1
                    repliesSinceSend = 0
                    continue   // sofort wieder fragen (wie nach dem Senden)
                }
                advance(to: t + pollMs)
            }
            result.counted = doneLabels
            return result
        }
    }

    /// ZD421t: Etikett 300 ms, Abfrage alle 100 ms; Zählverzögerung 0, unter einer Abfrage, 1,5 und 4 Abfragen
    /// (unter „zweimal leer“ – sonst sähe ein einzelnes, noch nicht verbuchtes Format wie ein leerer Drucker
    /// aus: die bekannte Lücke wie bei der Vorbereitung). Ein einzelner falscher Beleg bei einem Drucker, der
    /// wartende Formate nicht zählt (früher bis zu 18 Formate im Drucker), und eine verspätete Antwort.
    @Test("Zählverzögerung, falscher Beleg, verspätete Antwort: nie ein drittes Format, Zählung stimmt",
          arguments: [0, 50, 150, 400])
    func countLagSimulation(lag: Int) {
        for quantity in [1, 3] {
            for proven in [false, true] {
                let result = LagSimulation(lagMs: lag, quantity: quantity, proven: proven, idleConfirmMs: 500).run()
                #expect(result.maxInPrinter <= 2, "Verzögerung \(lag) ms, ^PQ\(quantity), Beleg \(proven)")
                #expect(result.accountingErrors == 0, "Verzögerung \(lag) ms, ^PQ\(quantity), Beleg \(proven)")
                #expect(result.printed == 20 * quantity && result.counted == 20 * quantity)
                // Schneller verbucht, als abgefragt wird: das wartende Format wird gesehen, nur am Ende ein
                // Vorschub. Langsamer: evtl. offen (kein drittes Format) – kostet Vorschübe, nie Etiketten.
                if lag < 100 { #expect(result.advances == 1) }
            }
        }
        guard lag == 0 else { return }
        for quantity in [1, 3] {
            let falseProof = LagSimulation(quantity: quantity, countsWaiting: false, proven: true).run()
            #expect(falseProof.maxInPrinter <= 2 && falseProof.accountingErrors == 0)
            #expect(falseProof.counted == 20 * quantity && falseProof.openReplies > 0)
            let late = LagSimulation(quantity: quantity, proven: true, lateMs: 350, lateFormat: 7).run()
            #expect(late.maxInPrinter <= 2 && late.accountingErrors == 0)
            #expect(late.counted == 20 * quantity && late.advances <= 2)
        }
        // Ein Drucker, der das wartende Format im Puffer zeigt, es aber an der nächsten Etikettengrenze des
        // druckenden (^PQ > 1) schon herausnimmt: „im Puffer gesehen, jetzt nicht mehr“ belegt dann nicht, dass es
        // begonnen hat – nur zusammen mit seiner vollen Menge, mindestens ``PacedFlightState/queuedRest``
        // (früher bis zu 9 Formate im Drucker, falscher Nachdruck, beim Neustart still fehlende Etiketten).
        for quantity in [2, 3, 5] {
            for lateMs in [0, 350] {
                let result = LagSimulation(quantity: quantity, formats: 12, preparesAtBoundary: true,
                                           lateMs: lateMs, lateFormat: 5).run()
                #expect(result.maxInPrinter <= 2, "^PQ\(quantity), verspätet \(lateMs)")
                #expect(result.accountingErrors == 0, "^PQ\(quantity), verspätet \(lateMs)")
                #expect(result.printed == 12 * quantity && result.counted == 12 * quantity)
            }
        }
    }

    /// Vorbereitungszeit eines Formats im virtuellen Drucker (``VirtualPrinter/setRenderTime(_:)``): länger
    /// als der Abfrageabstand (5 ms), viel kürzer als ``PacedJobOptions/idleConfirmInterval`` (siehe
    /// ``lookaheadOptions(render:)``).
    static let renderTime: Duration = .milliseconds(15)

    /// Optionen der Fälle mit Vorbereitungszeit: Der Sender darf ein Format, das der Drucker gerade
    /// vorbereitet (weder im Puffer noch mit Restetiketten), nicht für fertig halten – das setzt voraus,
    /// dass die Vorbereitung kürzer als ``PacedJobOptions/idleConfirmInterval`` ist. Mit 30 ms (``Paced/options``)
    /// reichte das nicht: Im vollen, parallelen Testlauf weckte der überlastete Thread-Pool das Druckwerk
    /// des virtuellen Druckers erst nach mehr als 30 ms wieder auf, der Sender zählte A (6 Etiketten) als
    /// gedruckt, bevor eins gedruckt war (ein Neustart danach verlor sie). Deshalb hier mit großem Abstand.
    private func lookaheadOptions(render: Bool) -> PacedJobOptions {
        var options = Paced.options
        if render { options.idleConfirmInterval = .milliseconds(500) }
        return options
    }

    @Test("25 Formate mit je einem Etikett: durchgedruckt, ein Vorschub an die Abreißkante (am Ende)",
          arguments: [false, true])
    func continuousTearOff(render: Bool) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        if render { await printer.setRenderTime(Self.renderTime) }
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: lookaheadOptions(render: render))
            .send(Paced.job(labels: 25), onEvent: log.append)
        #expect(result == PacedJobResult(printed: 25, total: 25, paced: true))
        #expect(await printer.printLog == Paced.expectedLog(labels: 25))
        #expect(await printer.tearOffAdvanceAfter == [25])
        #expect(await printer.maxWaitingFormats == 1)
        #expect(log.progress == Array(0...25))
    }

    /// macOS-CI („24 Vorschübe … erwartet 1 nach 25“): Die erste `~HS`-Antwort nach L12 und nach L13 kommt
    /// erst, als das vorige Etikett fertig ist und das neue druckt. Ob noch L11 oder schon L12 druckt, zeigt
    /// keine Antwort direkt (ein Drucker, der L12 erst später verbucht, sähe genauso aus): kein drittes
    /// Format – ein Vorschub nach 12, aber kein Abschalten des Vorauslaufs. L13 geht allein hinaus (ohne
    /// offenes Paar): kein weiterer Vorschub. Wie `continuous_tear_off_late_replies` im CUPS-Backend.
    @Test("Verspätete ~HS-Antworten mitten im Auftrag: ein Vorschub mehr, Vorauslauf bleibt an", arguments: [false, true])
    func lateRepliesContinuous(render: Bool) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        if render { await printer.setRenderTime(Self.renderTime) }
        await printer.delayStatusReply(afterLabel: "L12")
        await printer.delayStatusReply(afterLabel: "L13")
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: lookaheadOptions(render: render))
            .send(Paced.job(labels: 25), onEvent: log.append)
        #expect(result == PacedJobResult(printed: 25, total: 25, paced: true))
        #expect(await printer.printLog == Paced.expectedLog(labels: 25))
        // L13 geht allein in den leeren Drucker: Beginnt es vor der Abfrage, antwortet er sofort.
        #expect([[0], [0, 0]].contains(await printer.lateStatusReplies.map(\.formatsInBuffer)))
        #expect(await printer.tearOffAdvanceAfter == [12, 25])
        #expect(await printer.maxWaitingFormats == 1)
        #expect(log.progress == Array(0...25))
    }

    /// Verspätet beim ersten wartenden Format (L2): Ob der Drucker wartende Formate zählt, ist noch offen –
    /// der Sender wartet, bis L2 sicher fertig ist (ein Vorschub nach 2), schaltet den Vorauslauf aber nicht
    /// ab (früher: Vorschub nach jedem weiteren Etikett).
    @Test("Verspätete Antwort beim ersten wartenden Format: ein Vorschub mehr, Vorauslauf bleibt an")
    func lateReplyFirstPair() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.delayStatusReply(afterLabel: "L2")
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 25), onEvent: { _ in })
        #expect(result.printed == 25)
        #expect(await printer.printLog == Paced.expectedLog(labels: 25))
        #expect(await printer.lateStatusReplies.map(\.formatsInBuffer) == [0])
        #expect(await printer.tearOffAdvanceAfter == [2, 25])
        #expect(await printer.maxWaitingFormats == 1)
    }

    /// Grenze von „zweimal leer“: Der Drucker bereitet jedes Format länger vor (1 s), als
    /// ``PacedJobOptions/idleConfirmInterval`` (30 ms) wartet – der Sender zählt L2 als gedruckt, während es
    /// noch vorbereitet wird, und sendet L3. Jetzt ein Neustart: L2 ist verloren. Nicht stillschweigend – ein
    /// Format, das nie druckend gesehen wurde, gilt bis zum Beginn eines späteren als nicht geprüft.
    @Test("Neustart nach einem nur über „zweimal leer“ gezählten Format: als unsicher gemeldet")
    func restartAfterIdleConfirmed() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(30))
        await printer.setRenderTime(.seconds(1))
        await printer.setReprintAfterError(false)
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 4), onEvent: log.append)
        }
        #expect(await Paced.waitUntil(10) {
            let received = String(decoding: await printer.receivedData, as: UTF8.self)
            return received.contains("^FDL3^FS")
        })
        #expect(await printer.printLog == ["L1"])
        await flaky.breakConnection()
        await printer.restartDevice()
        let result = try await job.value
        #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
        #expect(await !printer.printLog.contains("L2"))
        #expect(result.uncertain >= 1)
        #expect(log.contains { if case .uncertain = $0 { return true } else { return false } })
    }

    @Test("Vorauslauf aus: immer nur ein Format im Drucker (je Etikett ein Vorschub)")
    func lookaheadOff() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(10))
        var options = Paced.options
        options.lookahead = false
        try await PacedJobSender(client: client, options: options).send(Paced.job(labels: 5), onEvent: { _ in })
        #expect(await printer.printLog == Paced.expectedLog(labels: 5))
        #expect(await printer.maxWaitingFormats == 0)
        #expect(await printer.tearOffAdvances == 5)
    }

    @Test("Papier leer, das nächste Format wartet, 1 nachdrucken: wartendes zuerst, nichts doppelt gesendet",
          arguments: [false, true])
    func paperOutWithWaitingFormat(render: Bool) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(40), gated: true)
        if render { await printer.setRenderTime(Self.renderTime) }
        await printer.scheduleFault(.mediaOut, afterLabels: 5, clearAfter: .milliseconds(150))
        var options = lookaheadOptions(render: render)
        options.reprintAfterError = 1
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options)
            .send(Paced.job(labels: 10), onEvent: log.append)
        #expect(result.printed == 10)
        #expect(result.reprinted == 1)
        // L6 unterbrochen (druckt der Drucker mit ^JZY erneut), L7 wartete schon, dann der Nachdruck von L5.
        #expect(await printer.printLog == ["L1", "L2", "L3", "L4", "L5", "L6", "L7", "L5", "L8", "L9", "L10"])
        #expect(log.reprintEvents == [.reprintSuggested(labels: [5], completed: 5, cause: .mediaOut),
                                      .reprinting(index: 1, total: 1), .reprinted(labels: 1)])
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.components(separatedBy: "^FDL7^FS").count == 2, "L7 mehrfach gesendet")
        #expect(received.components(separatedBy: "^FDL6^FS").count == 2, "L6 mehrfach gesendet")
        #expect(log.progress == log.progress.sorted())
        #expect(log.progress.last == 10)
        #expect(await !printer.isPrintingOrQueued, "Auftrag endete vor dem letzten Etikett")
    }

    @Test("Neustart mit zwei Formaten im Drucker: Rest des druckenden und das wartende ganz, nichts doppelt",
          arguments: [false, true])
    func powerCycleTwoInFlight(render: Bool) async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(60))
        if render { await printer.setRenderTime(Self.renderTime) }
        await printer.setReprintAfterError(false)
        await printer.holdPrinting(atLogCount: 2)   // das 3. A bleibt bis zum Neustart in Arbeit
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let data = Data(("~SD15\n^XA^FO10,10^FDA^FS^PQ6^XZ\n^XA^FO10,10^FDB^FS^PQ3^XZ\n"
                         + "^XA^FO10,10^FDC^FS^PQ1^XZ\n").utf8)
        let options = lookaheadOptions(render: render)
        let job = Task {
            try await PacedJobSender(client: client, options: options).send(data, onEvent: log.append)
        }
        // Der Sender hat „2 gedruckt, 4 Restexemplare“ gesehen, B wartet im Puffer.
        #expect(await Paced.waitUntil(10) {
            let waiting = await printer.maxWaitingFormats
            return (log.progress.last ?? 0) >= 2 && waiting >= 1
        })
        #expect(await printer.printLog.count == 2)
        await flaky.breakConnection()
        await printer.restartDevice()
        let result = try await job.value
        #expect(result.printed == 10)
        #expect(log.contains { $0 == .resending(labels: 7) })
        #expect(await printer.printLog == Array(repeating: "A", count: 6) + Array(repeating: "B", count: 3) + ["C"])
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.contains("^FDA^FS^PQ4^XZ"), "Rest von A nicht als ^PQ4 gesendet")
        #expect(received.components(separatedBy: "^FDB^FS^PQ3^XZ").count == 3, "B nicht genau zweimal gesendet")
        #expect(received.components(separatedBy: "^FDC^FS").count == 2, "C mehrfach gesendet")
        #expect(await printer.reprintsAfterError, "^JZY nach dem Neustart nicht erneut gesetzt")
    }

    /// Mit verspäteten Antworten nach L17 und L18 (macOS-CI: „Vorschübe nach [17, 18, 25]“, Vorauslauf danach
    /// aus): ein Vorschub nach 17 (offenes Paar, kein drittes Format), der Vorauslauf bleibt an.
    @Test("Gewollte Pause alle 10 (^PQ1,1,0,N bei Etikett 10 und 20): Pausen nur dort, kein ~PS",
          arguments: [[], ["L17", "L18"]])
    func programmedPausesWithLookahead(late: [String]) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.setQuantityPauses(true)
        for record in late { await printer.delayStatusReply(afterLabel: record) }
        var text = "~JA\n~SD15\n"
        for index in 1...25 {
            let pq = index == 10 || index == 20 ? "^PQ1,1,0,N" : "^PQ1"
            text += "^XA\n^FO10,10^A0N,30,30^FDL\(index)^FS\n\(pq)\n^XZ\n"
        }
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Data(text.utf8), onEvent: log.append)
        }
        // Bediener: zweimal die Pause-Taste.
        for _ in 0..<2 {
            #expect(await Paced.waitUntil { await printer.isPaused })
            try await Task.sleep(for: .milliseconds(80))
            await printer.setPaused(false)
        }
        let result = try await job.value
        #expect(result.printed == 25)
        #expect(await printer.programmedPauses == [10, 20])
        #expect(await printer.printLog == Paced.expectedLog(labels: 25))
        #expect(!log.contains { $0 == .resumeSent })
        #expect(await printer.maxWaitingFormats == 1)
        #expect(await printer.tearOffAdvanceAfter == (late.isEmpty ? [25] : [17, 25]))
        // L18 geht allein in den leeren Drucker: Beginnt es vor der Abfrage, antwortet er sofort.
        let lateReplies = await printer.lateStatusReplies.count
        #expect(late.isEmpty ? lateReplies == 0 : (1...2).contains(lateReplies))
    }

    @Test("Abbrechen mit wartendem Format: ~JA, danach druckt nichts mehr")
    func cancelWithWaitingFormat() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30))
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 20), onEvent: log.append)
        }
        #expect(await Paced.waitUntil {
            let waiting = await printer.maxWaitingFormats
            return (log.progress.last ?? 0) >= 2 && waiting >= 1
        })
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
        #expect(log.contains { if case .cancelled = $0 { return true } else { return false } })
        #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
        let printedCount = await printer.printLog.count
        try await Task.sleep(for: .milliseconds(120))
        #expect(await printer.printLog.count == printedCount)
        #expect(printedCount < 20)
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(received.hasSuffix("~JA"))
    }

    @Test("Drucker zählt das wartende Format nicht: nie mehr als zwei im Drucker, genau einmal, auch mit Neustart")
    func waitingFormatNotCounted() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(40))
        await printer.setReprintAfterError(false)
        await printer.setCountsWaitingFormats(false)
        await printer.holdPrinting(atLogCount: 4)   // ein 5. Etikett bleibt bis zum Neustart in Arbeit
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 8), onEvent: log.append)
        }
        // Nach dem ersten Paar ist der Vorauslauf aus (ein Format im Drucker): mitten im 5. Etikett neu
        // starten, nachdem der Sender L4 als fertig gezählt und L5 gesendet hat.
        #expect(await Paced.waitUntil(10) {
            let busy = await printer.isPrintingOrQueued
            return (log.progress.last ?? 0) >= 4 && busy
        })
        #expect(await printer.printLog.count == 4)
        await flaky.breakConnection()
        await printer.restartDevice()
        let result = try await job.value
        #expect(result.printed == 8)
        #expect(await printer.maxWaitingFormats <= 1)
        if result.uncertain == 0 {
            #expect(await printer.printLog == Paced.expectedLog(labels: 8))
        } else {
            // Fing eine Abfrage ein wartendes Format zufällig zwischen zwei Etiketten im Puffer, ist der
            // Vorauslauf beim Neustart evtl. noch an – dann wie ``notCountedRestart(hold:)``.
            Self.expectRestartSafe(await printer.printLog, labels: 8, uncertain: result.uncertain)
        }
    }

    /// Nach einem Neustart: nichts doppelt; fehlt ein Etikett, ist es als unsicher gemeldet.
    static func expectRestartSafe(_ printed: [String], labels: Int, uncertain: Int) {
        let expected = Paced.expectedLog(labels: labels)
        #expect(Set(printed).count == printed.count, "doppelt gedruckt: \(printed)")
        let missing = expected.filter { !printed.contains($0) }
        #expect(missing.count <= uncertain, "fehlt \(missing), unsicher gemeldet \(uncertain)")
    }

    /// Ein Drucker, der wartende Formate nicht zählt; Neustart, während das Etikett nach `hold` gedruckten in
    /// Arbeit ist. Ist der Vorauslauf da noch an, bleibt offen, ob das ältere der beiden Formate im Drucker
    /// noch druckt oder schon das jüngere: Der Sender sendet nur erneut, was in beiden Fällen fehlt, und meldet
    /// den Rest als unsicher – nie doppelt (früher: das ältere doppelt; wie `not_counted_restart_*` im
    /// CUPS-Backend).
    @Test("Drucker zählt wartende Formate nicht, Neustart bei offenem Paar: nichts doppelt, Fehlendes gemeldet",
          arguments: [1, 3])
    func notCountedRestart(hold: Int) async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(40))
        await printer.setReprintAfterError(false)
        await printer.setCountsWaitingFormats(false)
        await printer.holdPrinting(atLogCount: hold)
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 8), onEvent: { _ in })
        }
        // Der Sender hat mindestens zwei Antworten mit dem festgehaltenen Stand ausgewertet (er fragt erst
        // nach dem Auswerten erneut): Das zuletzt gesendete Format ist dann nicht mehr „frisch“ (wie
        // `held_status_queries >= 3` im CUPS-Backend; früher eine feste Wartezeit).
        #expect(await Paced.waitUntil(10) {
            let busy = await printer.isPrintingOrQueued
            let held = await printer.heldStatusQueries
            return await printer.printLog.count >= hold && busy && held >= 3
        })
        await flaky.breakConnection()
        await printer.restartDevice()
        let result = try await job.value
        #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
        Self.expectRestartSafe(await printer.printLog, labels: 8, uncertain: result.uncertain)
        #expect(await printer.maxWaitingFormats <= 1)
    }

    /// Ein Drucker, der ein gerade empfangenes Format erst später im Puffer zählt: 3 ms (kürzer als der
    /// Abfrageabstand von 5 ms), 8 ms (1,6 Abfragen) und 20 ms (4 Abfragen). Antworten, die es noch nicht
    /// zeigen, dürfen nie „das jüngere druckt“ heißen – sonst gälte das ältere als fertig, und der Sender
    /// schickte ein drittes Format (früher mit dem Beleg „zählt wartende Formate“ bei jeder Verzögerung über
    /// einer Abfrage; wie `count_lag*` im CUPS-Backend). ``VirtualPrinter/requireStatusQueries(perLabel:)``
    /// hält das ältere Etikett, bis eine Abfrage das wartende gezählt sehen konnte: genau ein Vorschub, auch im
    /// überlasteten parallelen Testlauf. „Zweimal leer“ hier 500 ms (das erste Format, noch nicht verbucht,
    /// sähe sonst wie ein leerer Drucker aus – die bekannte Lücke wie bei der Vorbereitung).
    @Test("Drucker zählt ein gerade empfangenes Format verzögert: höchstens eins wartet, ein Vorschub",
          arguments: [3, 8, 20])
    func countLag(milliseconds: Int) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.setCountLag(.milliseconds(milliseconds))
        let result = try await PacedJobSender(client: client, options: lookaheadOptions(render: true))
            .send(Paced.job(labels: 25), onEvent: { _ in })
        #expect(result == PacedJobResult(printed: 25, total: 25, paced: true))
        #expect(await printer.printLog == Paced.expectedLog(labels: 25))
        #expect(await printer.maxWaitingFormats == 1)
        #expect(await printer.tearOffAdvanceAfter == [25])
    }

    @Test("Verzögert gezählt, Papier leer mitten im 11. Etikett, 2 nachdrucken: das 9. und 10.", arguments: [3, 8])
    func countLagReprint(milliseconds: Int) async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(30), gated: true)
        await printer.setCountLag(.milliseconds(milliseconds))
        await printer.scheduleFault(.mediaOut, afterLabels: 10, clearAfter: .milliseconds(150))
        var options = lookaheadOptions(render: true)
        options.reprintAfterError = 2
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: options)
            .send(Paced.job(labels: 16), onEvent: log.append)
        #expect(result.reprinted == 2)
        #expect(log.reprintEvents.first == .reprintSuggested(labels: [9, 10], completed: 10, cause: .mediaOut))
        let names = Paced.expectedLog(labels: 16)
        #expect(Paced.reprintOrders(Array(names.prefix(11)), reprint: ["L9", "L10"], after: Array(names.dropFirst(11)))
            .contains(await printer.printLog))
        #expect(await printer.maxWaitingFormats == 1)
    }

    /// Neustart, während L2 druckt (Testhalt) und L3 gesendet, aber noch nicht verbucht ist (der Drucker zählt
    /// es erst nach 30 s – also nie vor dem Neustart). Belegt ist schon, dass der Drucker wartende Formate
    /// zählt; trotzdem heißt „Puffer leer, Rest 1“ nicht „L3 druckt“. Früher: L2 als gedruckt gezählt, L4
    /// gesendet, nach dem Neustart L2 still verloren. Jetzt: kein drittes Format, offen – nichts doppelt,
    /// Fehlendes als unsicher gemeldet (wie `count_lag_restart` im CUPS-Backend).
    @Test("Verzögert verbuchtes Format beim Neustart: kein drittes Format, nichts doppelt, Fehlendes gemeldet")
    func countLagRestart() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(30))
        await printer.setReprintAfterError(false)
        await printer.setCountLag(.seconds(30), forLabel: "L3")
        await printer.requireStatusQueries(perLabel: 2)   // L1 erst fertig, wenn der Sender L2 wartend sah (Beleg)
        await printer.holdPrinting(atLogCount: 1)   // L2 bleibt bis zum Neustart in Arbeit
        let flaky = FlakyConnection(printer: printer)
        let client = await KitTestSupport.makeClient(flaky)
        let job = Task {
            try await PacedJobSender(client: client, options: Paced.options).send(Paced.job(labels: 6), onEvent: { _ in })
        }
        // L3 ist angekommen; danach mindestens zwei ausgewertete Antworten (der Sender fragt erst nach dem
        // Auswerten der vorigen erneut – also bis zur dritten Abfrage nach dem Ankommen warten).
        #expect(await Paced.waitUntil(10) {
            String(decoding: await printer.receivedData, as: UTF8.self).contains("^FDL3^FS")
        })
        let queries = await printer.heldStatusQueries
        #expect(await Paced.waitUntil(10) { await printer.heldStatusQueries >= queries + 3 })
        let received = String(decoding: await printer.receivedData, as: UTF8.self)
        #expect(!received.contains("^FDL4^FS"), "drittes Format gesendet, während L2 druckt")
        await flaky.breakConnection()
        await printer.restartDevice()
        let result = try await job.value
        #expect(await Paced.waitUntil { await !printer.isPrintingOrQueued })
        Self.expectRestartSafe(await printer.printLog, labels: 6, uncertain: result.uncertain)
        #expect(await printer.maxWaitingFormats <= 1)
    }

    @Test("Drucker zählt das wartende Format nicht, ohne Neustart: höchstens eins wartet, endet nach dem letzten")
    func waitingFormatNotCountedContinuous() async throws {
        let (printer, client) = try await makeTimedPrinter(printTime: .milliseconds(20))
        await printer.setCountsWaitingFormats(false)
        let data = Data((String(decoding: Paced.job(labels: 6), as: UTF8.self)
                         + "^XA\n^FO10,10^A0N,30,30^FDQ^FS\n^PQ3\n^XZ\n").utf8)
        let result = try await PacedJobSender(client: client, options: Paced.options).send(data, onEvent: { _ in })
        #expect(result.printed == 9)
        #expect(await printer.printLog == Paced.expectedLog(labels: 6) + ["Q", "Q", "Q"])
        #expect(await printer.maxWaitingFormats <= 1)
        #expect(await !printer.isPrintingOrQueued)
    }

    @Test("Verbindung reißt ab, während ein Format unterwegs ist (Daten verloren): Hinweis statt „alle gedruckt“")
    func lostFormatOnDrop() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.setPrintTime(.milliseconds(30))
        await printer.setReprintAfterError(false)
        let flaky = FlakyConnection(printer: printer)
        await flaky.loseWrite(containing: "^FDL7^FS")
        let client = await KitTestSupport.makeClient(flaky)
        let log = EventLog()
        let result = try await PacedJobSender(client: client, options: Paced.options)
            .send(Paced.job(labels: 10), onEvent: log.append)
        #expect(result.uncertain == 1)
        #expect(log.contains { $0 == .uncertain(labels: 1) })
        let printed = await printer.printLog
        #expect(printed == Paced.expectedLog(labels: 10).filter { $0 != "L7" })
        #expect(!log.contains { if case .resending = $0 { return true } else { return false } })
    }
}
