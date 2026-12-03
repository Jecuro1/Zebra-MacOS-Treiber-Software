import Foundation
import Testing
@testable import LabelWerkCore
@testable import LabelWerkImaging

/// Pausieren/Schneiden alle N Etiketten, gezählt über den ganzen Auftrag (ARCHITECTURE.md §8).
///
/// Regression (ZD421, „Pausieren: Nach Etiketten – 10“): Jede Seite war ein eigenes Format mit
/// `^PQ1,10,0,N`; Zebra pausiert aber (beobachtet, nicht dokumentiert) auch am Ende der Menge eines
/// Formats – der Drucker hielt nach
/// jedem Etikett an. Erwartet wird: 10 drucken, Pause, Taste, die nächsten 10 …
@Suite("JobEncoder – Pausieren/Schneiden alle N")
struct JobEncoderGroupTests {

    static let page = MonoBitmap(width: 8, height: 2, data: [0xFF, 0x81])
    static let body = "^XA\n^PW8\n^LL2\n^LH0,0\n^PON\n^PMN\n^FO0,0^GFA,2,2,1,FF81^FS\n"

    static func encode(_ settings: PrintSettings, pages: Int, copies: Int, collate: Bool) throws -> String {
        let encoder = JobEncoder(language: .zpl, resolution: .dpi203, settings: settings)
        let data = try encoder.encode(pages: Array(repeating: page, count: pages), copies: copies, collate: collate)
        return String(decoding: data, as: UTF8.self)
    }

    /// Je Format der Text ab `^PQ` bis vor `^XZ` (Zeilenumbrüche als Leerzeichen).
    static func tails(_ text: String) -> [String] {
        text.components(separatedBy: "^XZ\n").dropLast().map { format in
            guard let range = format.range(of: "^PQ") else { return "" }
            return format[range.lowerBound...].split(separator: "\n").joined(separator: " ")
        }
    }

    static func ones(_ n: Int) -> [String] { Array(repeating: "^PQ1", count: n) }

    struct PauseCase: Sendable, CustomTestStringConvertible {
        var pages: Int
        var copies: Int
        var collate: Bool
        var expected: [String]
        var testDescription: String { "\(pages) Seiten × \(copies)\(collate ? " sortiert" : "")" }
    }

    static let pauseCases: [PauseCase] = [
        // eine Seite, 25 Kopien → 10, Pause, 10, Pause, 5
        PauseCase(pages: 1, copies: 25, collate: true, expected: ["^PQ20,10,0,N", "^PQ5"]),
        // 25 Seiten → Pause nach Etikett 10 und 20, nicht nach jedem
        PauseCase(pages: 25, copies: 1, collate: true,
                  expected: ones(9) + ["^PQ1,1,0,N"] + ones(9) + ["^PQ1,1,0,N"] + ones(5)),
        // 20 Seiten → keine Pause nach dem letzten Etikett des Auftrags
        PauseCase(pages: 20, copies: 1, collate: true, expected: ones(9) + ["^PQ1,1,0,N"] + ones(10)),
        // Kopien über die Grenze: 3 Seiten × 4 einzeln → 4, 4, 2 | Pause | 2
        PauseCase(pages: 3, copies: 4, collate: false, expected: ["^PQ4", "^PQ4", "^PQ2,2,0,N", "^PQ2"]),
        // sortiert: 12 Etiketten je 1
        PauseCase(pages: 3, copies: 4, collate: true, expected: ones(9) + ["^PQ1,1,0,N", "^PQ1", "^PQ1"]),
        // Kopf, volle Gruppen, Rest
        PauseCase(pages: 2, copies: 17, collate: false,
                  expected: ["^PQ10,10,0,N", "^PQ7", "^PQ3,3,0,N", "^PQ10,10,0,N", "^PQ4"]),
        // genau volle Gruppen: die letzte steht allein und pausiert nicht
        PauseCase(pages: 1, copies: 30, collate: true, expected: ["^PQ20,10,0,N", "^PQ10"]),
        PauseCase(pages: 1, copies: 10, collate: true, expected: ["^PQ10"]),
    ]

    @Test("Pause alle 10", arguments: pauseCases)
    func pauseEveryTen(_ c: PauseCase) throws {
        let text = try Self.encode(PrintSettings(compression: .hex, pauseEvery: 10), pages: c.pages,
                                   copies: c.copies, collate: c.collate)
        #expect(Self.tails(text) == c.expected)
        // Jedes Format enthält den vollständigen Etikettenrumpf.
        let formats: [String] = c.expected.map { tail in
            Self.body + tail.replacingOccurrences(of: " ", with: "\n") + "\n^XZ\n"
        }
        #expect(text == formats.joined())
    }

    @Test("Pause nach jedem Etikett (außer dem letzten) und größer als der Auftrag")
    func pauseEdgeCases() throws {
        #expect(Self.tails(try Self.encode(PrintSettings(compression: .hex, pauseEvery: 1), pages: 1, copies: 3,
                                           collate: true)) == ["^PQ2,1,0,N", "^PQ1"])
        #expect(Self.tails(try Self.encode(PrintSettings(compression: .hex, pauseEvery: 1), pages: 3, copies: 1,
                                           collate: true)) == ["^PQ1,1,0,N", "^PQ1,1,0,N", "^PQ1"])
        #expect(Self.tails(try Self.encode(PrintSettings(compression: .hex, pauseEvery: 9999), pages: 3, copies: 3,
                                           collate: false)) == ["^PQ3", "^PQ3", "^PQ3"])
        // Pause hat Vorrang vor dem Schneiden
        #expect(Self.tails(try Self.encode(PrintSettings(compression: .hex, cutEvery: 2, pauseEvery: 4), pages: 1,
                                           copies: 8, collate: true)) == ["^PQ4,4,0,N", "^PQ4"])
    }

    struct CutCase: Sendable, CustomTestStringConvertible {
        var every: Int
        var pages: Int
        var copies: Int
        var collate: Bool
        var expected: [String]
        var testDescription: String { "alle \(every): \(pages) Seiten × \(copies)\(collate ? " sortiert" : "")" }
    }

    static let cutCases: [CutCase] = [
        CutCase(every: 5, pages: 1, copies: 3, collate: true, expected: ["^PQ3,3,0,Y"]),
        CutCase(every: 2, pages: 5, copies: 1, collate: true,
                expected: ["^PQ1,1,0,Y ^XB", "^PQ1,1,0,Y", "^PQ1,1,0,Y ^XB", "^PQ1,1,0,Y", "^PQ1,1,0,Y"]),
        CutCase(every: 10, pages: 1, copies: 25, collate: true, expected: ["^PQ20,10,0,Y", "^PQ5,5,0,Y"]),
        CutCase(every: 10, pages: 2, copies: 17, collate: false,
                expected: ["^PQ10,10,0,Y", "^PQ7,7,0,Y ^XB", "^PQ3,3,0,Y", "^PQ10,10,0,Y", "^PQ4,4,0,Y"]),
        CutCase(every: 10, pages: 1, copies: 20, collate: true, expected: ["^PQ20,10,0,Y"]),
        CutCase(every: 9999, pages: 3, copies: 2, collate: false,
                expected: ["^PQ2,2,0,Y ^XB", "^PQ2,2,0,Y ^XB", "^PQ2,2,0,Y"]),
    ]

    @Test("Schneiden: an jeder Grenze und nach dem letzten Etikett, sonst ^XB", arguments: cutCases)
    func cutEvery(_ c: CutCase) throws {
        let text = try Self.encode(PrintSettings(compression: .hex, cutEvery: c.every), pages: c.pages,
                                   copies: c.copies, collate: c.collate)
        #expect(Self.tails(text) == c.expected)
    }

    @Test("^JUS nur im ersten Format, Etikettenendbefehle in jedem; eigene Steuerzeichen")
    func firstFormatAndControlCharacters() throws {
        let settings = PrintSettings(compression: .hex, saveToPrinter: true, pauseEvery: 2, labelEndCommands: "LE")
        #expect(Self.tails(try Self.encode(settings, pages: 1, copies: 5, collate: true))
                == ["^PQ4,2,0,N ^JUS LE", "^PQ1 LE"])
        var custom = PrintSettings(compression: .hex, cutEvery: 2)
        custom.controlCharacters = ControlCharacters(formatPrefix: 126, controlPrefix: 94, delimiter: 59)
        let text = try Self.encode(custom, pages: 3, copies: 1, collate: true)
        #expect(text.contains("~PQ1;1;0;Y\n~XB\n~XZ\n"))
        #expect(text.hasSuffix("~PQ1;1;0;Y\n~XZ\n"))
    }

    @Test("Formatteilung: höchstens drei Formate, Grenzen, Summe = Menge")
    func groupsInvariant() {
        var failures: [String] = []
        for every in 1...12 {
            for printed in 0..<30 {
                for quantity in 1...40 {
                    for pause in [false, true] {
                        for last in [false, true] {
                            let formats = ZPLGroups.formats(printed: printed, quantity: quantity, every: every,
                                                            pause: pause, last: last)
                            let label = "every \(every) printed \(printed) q \(quantity) pause \(pause) last \(last)"
                            if !(1...3).contains(formats.count) { failures.append("\(label): Anzahl") }
                            if formats.map(\.quantity).reduce(0, +) != quantity { failures.append("\(label): Summe") }
                            var position = printed
                            for (index, format) in formats.enumerated() {
                                position += format.quantity
                                let boundary = position % every == 0
                                let isLast = index == formats.count - 1
                                if !isLast && !boundary { failures.append("\(label): Grenze \(index)") }
                                let final = last && isLast
                                let ok: Bool
                                switch format.end {
                                case .pause: ok = pause && boundary && !final
                                case .plain: ok = pause && (!boundary || final)
                                case .cut: ok = !pause && (boundary || final)
                                case .cutHeld: ok = !pause && !boundary && !final
                                }
                                if !ok { failures.append("\(label): Ende \(index) \(format.end)") }
                            }
                        }
                    }
                }
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(10))")
    }
}
