import Foundation
import Testing
@testable import LabelWerkKit

/// Etikett einmessen (`PrinterClient.measureMedia(timing:)`): `~JC` senden, warten, bis der Drucker
/// wieder bereit ist, und die gemessene Länge lesen – gegen den virtuellen Drucker.
@Suite("Etikett einmessen (~JC)")
struct MeasureMediaTests {

    /// Kurze Zeiten für Tests; großzügige Obergrenze, da ausgelastete CI-Rechner Tests sekundenlang anhalten.
    static let fast = MediaMeasurementTiming(minimumWait: .milliseconds(30), pollInterval: .milliseconds(20),
                                             unchangedSettle: .milliseconds(150), timeout: .seconds(20))

    /// 50 × 30 mm-Auftrag (203 dpi: 400 × 240 Punkte) wie vom Treiber: `^PW`/`^LL` in jedem Format.
    static let job30mm = "^XA^PW400^LL240^FO20,20^A0N,30,30^FDLabelWerk^FS^XZ"

    @Test("Aufträge stellen 30 mm ein, eingelegt sind 40 mm: readMediaSize meldet 30, Einmessen 40 mm")
    func measuresPhysicalLength() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 320, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        try await client.printZPL(Self.job30mm)
        #expect(await printer.sgdValue("zpl.label_length") == "240")

        // Die eingestellte Länge ist nur das Echo von ^LL.
        let echoed = try #require(await client.readMediaSize())
        #expect(echoed.heightMM == 30 && echoed.lengthSource == .sgd)

        let labelsBefore = await printer.labelsPrinted
        let measured = try await client.measureMedia(timing: Self.fast)
        #expect(measured.lengthDots == 320)
        #expect(measured.heightMM == 40)
        #expect(measured.widthDots == 400 && measured.widthMM == 50)
        #expect(measured.lengthSource == .measured)
        #expect(measured.tracking == .gap)
        #expect(await printer.sgdValue("zpl.label_length") == "320")
        // Beim Einmessen schiebt der Drucker Etiketten vor.
        #expect(await printer.labelsPrinted > labelsBefore)
    }

    @Test("Kalibrierung mit Dauer: Ergebnis erst nach der Messung, ohne SGD aus ~HS")
    func waitsForCalibration() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 320, tracking: .gap)
        await printer.setCalibrationTime(.milliseconds(200))
        await printer.setSupportsSGD(false)
        let client = await KitTestSupport.makeClient(printer)
        // Ohne SGD: Auflösung und Breite aus ~HI bzw. dem erkannten Katalogmodell.
        _ = try await client.identify()
        try await client.printZPL(Self.job30mm)
        #expect(await client.readMediaSize()?.lengthSource == .hostStatus)

        // Die Kalibrierung dauert länger als die Mindestwartezeit: Erst die geänderte Länge beendet das Warten.
        var timing = Self.fast
        timing.unchangedSettle = .seconds(2)
        let clock = ContinuousClock()
        let start = clock.now
        let measured = try await client.measureMedia(timing: timing)
        #expect(clock.now - start >= .milliseconds(200))
        #expect(clock.now - start < timing.unchangedSettle)
        #expect(measured.lengthDots == 320 && measured.heightMM == 40)
        #expect(measured.lengthSource == .measured)
        #expect(await printer.isCalibrating == false)
    }

    @Test("Länge stimmt bereits: unverändertes Ergebnis nach der Beobachtungszeit")
    func unchangedLength() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 240, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        try await client.printZPL(Self.job30mm)
        let clock = ContinuousClock()
        let start = clock.now
        let measured = try await client.measureMedia(timing: Self.fast)
        #expect(measured.heightMM == 30 && measured.lengthSource == .measured)
        #expect(clock.now - start >= Self.fast.unchangedSettle)
    }

    @Test("Papier leer während der Messung: Fehler paperOut, Länge bleibt")
    func paperOutDuringCalibration() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 320, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        try await client.printZPL(Self.job30mm)
        await printer.setCalibrationTime(.milliseconds(60))
        await printer.failNextCalibration(with: .mediaOut)
        // Lange Beobachtungszeit: Unter Last darf eine noch laufende Kalibrierung (unveränderte Länge)
        // nicht als fertige gelten – das Ergebnis muss der gemeldete Papierfehler sein.
        var timing = Self.fast
        timing.unchangedSettle = .seconds(2)
        await #expect(throws: MediaMeasurementError.paperOut) {
            try await client.measureMedia(timing: timing)
        }
        #expect(await printer.isCalibrating == false)
        #expect(await printer.isMediaOut)
        #expect(await printer.sgdValue("zpl.label_length") == "240")
        #expect(MediaMeasurementError.paperOut.errorDescription?.contains("Papier leer") == true)
    }

    @Test("Druckkopf offen, Pause, laufender Auftrag, Endlosmaterial: Fehler ohne ~JC")
    func preflightErrors() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 320, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        try await client.printZPL(Self.job30mm)

        await printer.setHeadOpen(true)
        await #expect(throws: MediaMeasurementError.headOpen) { try await client.measureMedia(timing: Self.fast) }
        await printer.setHeadOpen(false)

        await printer.setPaused(true)
        await #expect(throws: MediaMeasurementError.paused) { try await client.measureMedia(timing: Self.fast) }
        await printer.setPaused(false)

        await printer.setPrintTime(.seconds(5))
        try await client.printZPL("^XA^PW400^LL240^FDA^FS^PQ3^XZ")
        await #expect(throws: MediaMeasurementError.busy) { try await client.measureMedia(timing: Self.fast) }
        await printer.setPrintTime(nil)
        try await client.send("~JA")

        // Nichts davon hat kalibriert.
        #expect(await printer.sgdValue("zpl.label_length") == "240")

        await printer.loadMedia(lengthDots: 1218, tracking: .continuous)
        await #expect(throws: MediaMeasurementError.continuousMedia) {
            try await client.measureMedia(timing: Self.fast)
        }
    }

    @Test("Drucker wird nicht fertig: Zeitüberschreitung als eigener Fehler")
    func timeout() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 240, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        let timing = MediaMeasurementTiming(minimumWait: .milliseconds(20), pollInterval: .milliseconds(20),
                                            unchangedSettle: .seconds(5), timeout: .milliseconds(200))
        await #expect(throws: MediaMeasurementError.timedOut) { try await client.measureMedia(timing: timing) }
    }

    @Test("Pause nach der Messung (zweimal gemeldet): Fehler paused")
    func pausedAfterCalibration() async throws {
        let printer = try await KitTestSupport.makePrinter()
        await printer.loadMedia(widthDots: 400, lengthDots: 320, tracking: .gap)
        let client = await KitTestSupport.makeClient(printer)
        await printer.failNextCalibration(with: .paused)
        await #expect(throws: MediaMeasurementError.paused) { try await client.measureMedia(timing: Self.fast) }
    }

    @Test("EPL, CPCL und Verbindungen ohne Rückkanal: Fehler, readMediaSize nil")
    func unsupported() async throws {
        let printer = try await KitTestSupport.makePrinter()
        for language in [PrinterLanguage.epl, .cpcl] {
            let client = await KitTestSupport.makeClient(printer, language: language)
            await #expect(throws: MediaMeasurementError.unsupportedLanguage(language)) {
                try await client.measureMedia(timing: Self.fast)
            }
        }
        let queue = await KitTestSupport.makeClient(CUPSQueueConnection(queue: "LabelWerkTest"))
        await #expect(throws: MediaMeasurementError.notBidirectional) {
            try await queue.measureMedia(timing: Self.fast)
        }
        #expect(await queue.readMediaSize() == nil)
    }
}
