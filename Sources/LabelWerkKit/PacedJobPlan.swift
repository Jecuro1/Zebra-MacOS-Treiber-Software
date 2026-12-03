import Foundation
import LabelWerkCore

/// Ein ZPL-Auftrag, zerlegt für den Versand Etikett für Etikett (``PacedJobSender``).
///
/// * ``prologue``: alles vor dem ersten Format (`~JA`, Startbefehle, `~SD`, `~TA`, `~JS`, `~JC`,
///   SGD-Zeile …) – wird einmal vorab gesendet.
/// * ``segments``: je ein **druckendes** Format (`^XA … ^XZ`) samt allem, was seit dem vorigen
///   Segment davor steht – Zeilenenden, Downloads (`~DG`, `~DY`) und nicht druckende Formate wie
///   `^XA^MF…^XZ` oder `^XA^ST…^XZ` vor dem Etikett. So wartet der Sender nur nach Etiketten.
/// * ``epilogue``: Rest nach dem letzten druckenden Format (Endbefehle, abschließende nicht
///   druckende Formate, ein Format ohne `^XZ`).
///
/// Formatpräfix, Steuerpräfix und Trennzeichen („Intern“, `lwControlChars`) werden übergeben oder
/// erkannt (``detectCharacters(in:)``). Binärdaten von `^GFB`/`^GFC` und `~DY` (Format `B`/`C`)
/// werden exakt übersprungen, damit zufällige Bytes wie `^XZ` darin kein Format beenden.
///
/// Ein Format gilt als druckend, wenn es ein Feld oder eine Grafik enthält (`^FD`, `^FV`, `^GF`,
/// `^GB`, `^GC`, `^GD`, `^GE`, `^GS`, `^XG`, `^IM`, `^XF`) und kein Format speichert (`^DF`). Die
/// Menge stammt aus `^PQ` (ohne Angabe 1).
public struct PacedJobPlan: Sendable, Hashable {

    /// Ein druckendes Format mit allen Daten seit dem vorigen Segment.
    public struct Segment: Sendable, Hashable {
        /// Zu sendende Bytes.
        public var data: Data
        /// Exemplare dieses Formats (`^PQ`, mindestens 1).
        public var quantity: Int
        /// Byte-Bereich der `^PQ`-Menge in ``data`` (`nil`, wenn das Format kein `^PQ` hat).
        public var quantityRange: Range<Int>?
        /// Die übrigen Werte von `^PQq,p,r,o` des druckenden Formats (`nil` ohne `^PQ`).
        public var quantityCommand: QuantityCommand?
        /// `^XB` (samt Zeilenende) im druckenden Format: im Schneidemodus kein Schnitt und kein
        /// Rückzug am Formatende (`nil` ohne).
        public var holdRange: Range<Int>?

        /// `^PQq,p,r,o` eines Formats (ohne die Menge q, siehe ``Segment/quantity``). Mit p > 0
        /// pausiert der Drucker (o = N) bzw. schneidet ohne Pause (o = Y) nach je p Etiketten und –
        /// beobachtet am ZD421, nicht dokumentiert – am Ende der Menge (ARCHITECTURE.md §8).
        public struct QuantityCommand: Sendable, Hashable {
            /// p (0 = ohne Pause bzw. Schnitt).
            public var group: Int
            /// r (Wiederholungen serialisierter Felder).
            public var replicates: Int
            /// o = Y („Pause übergehen“): mit p > 0 Schnitt statt Pause.
            public var overridePause: Bool
            /// Byte-Bereich aller Parameter nach „PQ“ in ``Segment/data``.
            public var parameters: Range<Int>
            /// Trennzeichen der Parameter.
            public var delimiter: UInt8

            public init(group: Int = 0, replicates: Int = 0, overridePause: Bool = false, parameters: Range<Int>,
                        delimiter: UInt8 = 0x2C) {
                self.group = group
                self.replicates = replicates
                self.overridePause = overridePause
                self.parameters = parameters
                self.delimiter = delimiter
            }

            /// Schnittformat (o = Y mit p > 0).
            public var cuts: Bool { overridePause && group > 0 }
        }

        public init(data: Data, quantity: Int, quantityRange: Range<Int>? = nil,
                    quantityCommand: QuantityCommand? = nil, holdRange: Range<Int>? = nil) {
            self.data = data
            self.quantity = max(1, quantity)
            self.quantityRange = quantityRange
            self.quantityCommand = quantityCommand
            self.holdRange = holdRange
        }

        /// Für einen Nachdruck von `quantity` Etiketten: Ein Nachdruck pausiert nie (`^PQk`, bei
        /// Wiederholungen `^PQk,0,r,N`) und wird im Schneidemodus geschnitten und ausgegeben (aus einem
        /// Schnittformat `^PQk,k,0,Y` ohne `^XB`). Sonst bliebe `^PQk,p,0,N` stehen, und der Drucker
        /// pausierte nach dem Nachdruck – bzw. hielte ihn mit `^XB` bis zum nächsten Auftrag zurück.
        public func forReprint(quantity: Int) -> Segment {
            guard let command = quantityCommand else { return self }   // ohne ^PQ: Menge 1
            if command.cuts {
                return rewritten(quantity: quantity, group: quantity, keepHold: false)
            }
            return rewritten(quantity: quantity, group: 0, keepHold: true)
        }

        /// Die restlichen `remaining` Exemplare nach einem Neustart des Druckers, ohne Pausen bzw.
        /// Schnitte zu verschieben: Liegt der Stand (``quantity`` − `remaining`) auf einer Grenze von p,
        /// ein Segment mit demselben p; sonst zuerst bis zur nächsten Grenze (`^PQx,x,0,o`, ohne `^XB`),
        /// dann der Rest mit dem ursprünglichen p. Endet der Rest vor der nächsten Grenze, pausiert bzw.
        /// schneidet er wie das Format an seinem Ende.
        public func forResend(remaining: Int) -> [Segment] {
            let remaining = min(quantity, max(1, remaining))
            let done = quantity - remaining
            guard done > 0 else { return [self] }
            guard let command = quantityCommand else { return [self] }
            let group = command.group
            if group <= 0 || done % group == 0 {
                return [rewritten(quantity: remaining, group: group, keepHold: true)]
            }
            let toBoundary = group - done % group
            if toBoundary >= remaining {
                return [rewritten(quantity: remaining, group: remaining, keepHold: true)]
            }
            return [rewritten(quantity: toBoundary, group: toBoundary, keepHold: false),
                    rewritten(quantity: remaining - toBoundary, group: group, keepHold: true)]
        }

        /// Ersetzt alle `^PQ`-Parameter (Menge `quantity`, p = `group`, r und o bleiben) und entfernt ohne
        /// `keepHold` ein `^XB`. Ohne `^PQ` unverändert.
        private func rewritten(quantity: Int, group: Int, keepHold: Bool) -> Segment {
            guard let command = quantityCommand else { return self }
            let quantity = max(1, quantity)
            let group = max(0, group)
            let delimiter = String(UnicodeScalar(command.delimiter))
            let text: String
            if group == 0 && command.replicates <= 0 && !command.overridePause {
                text = String(quantity)
            } else {
                text = [String(quantity), String(group), String(max(0, command.replicates)),
                        command.overridePause ? "Y" : "N"].joined(separator: delimiter)
            }
            var edits: [(range: Range<Int>, bytes: [UInt8], parameters: Bool)] = [(command.parameters, Array(text.utf8), true)]
            if !keepHold, let hold = holdRange { edits.append((hold, [], false)) }
            edits.sort { $0.range.lowerBound < $1.range.lowerBound }
            let source = [UInt8](data)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(source.count + text.utf8.count)
            var cursor = 0
            var parameters = command.parameters
            for edit in edits {
                bytes.append(contentsOf: source[cursor..<edit.range.lowerBound])
                if edit.parameters { parameters = bytes.count..<(bytes.count + edit.bytes.count) }
                bytes.append(contentsOf: edit.bytes)
                cursor = edit.range.upperBound
            }
            bytes.append(contentsOf: source[cursor...])
            var hold: Range<Int>?
            if keepHold, let old = holdRange {
                let delta = old.lowerBound >= command.parameters.upperBound ? parameters.count - command.parameters.count : 0
                hold = (old.lowerBound + delta)..<(old.upperBound + delta)
            }
            var newCommand = command
            newCommand.group = group
            newCommand.parameters = parameters
            let digits = String(quantity).utf8.count
            return Segment(data: Data(bytes), quantity: quantity,
                           quantityRange: parameters.lowerBound..<(parameters.lowerBound + digits),
                           quantityCommand: newCommand, holdRange: hold)
        }

        /// Dasselbe Segment mit verschobenen Byte-Bereichen (`shift` liefert die Verschiebung für eine
        /// Position); die Daten setzt der Aufrufer.
        func shiftingRanges(_ shift: (Int) -> Int) -> Segment {
            func move(_ range: Range<Int>) -> Range<Int> {
                let delta = shift(range.lowerBound)
                return (range.lowerBound + delta)..<(range.upperBound + delta)
            }
            var copy = self
            copy.quantityRange = quantityRange.map(move)
            copy.quantityCommand?.parameters = quantityCommand.map { move($0.parameters) } ?? 0..<0
            copy.holdRange = holdRange.map(move)
            return copy
        }

        /// Dasselbe Segment mit einer anderen Menge; p, r, o und `^XB` bleiben (für Nachdruck und
        /// Wiederholung ``forReprint(quantity:)`` bzw. ``forResend(remaining:)``). Ohne `^PQ`
        /// unverändert.
        public func withQuantity(_ quantity: Int) -> Segment {
            let quantity = max(1, quantity)
            guard quantity != self.quantity else { return self }
            guard let range = quantityRange else { return self }
            var bytes = [UInt8](data)
            let digits = Array(String(quantity).utf8)
            bytes.replaceSubrange(range, with: digits)
            let delta = digits.count - range.count
            var result = shiftingRanges { $0 >= range.upperBound ? delta : 0 }
            result.data = Data(bytes)
            result.quantity = quantity
            result.quantityRange = range.lowerBound..<(range.lowerBound + digits.count)
            if let parameters = quantityCommand?.parameters, parameters.contains(range.lowerBound) {
                result.quantityCommand?.parameters = parameters.lowerBound..<(parameters.upperBound + delta)
            }
            return result
        }

        /// Für einen Nachdruck: ohne die nicht druckenden Formate, die die Echtzeituhr stellen
        /// (`^XA^ST…^XZ`, von `JobEncoder` vor Etiketten geschrieben) – sonst stellte jeder Nachdruck die
        /// Uhr auf die Zeit des ursprünglichen Drucks zurück. Downloads und andere Formate davor bleiben
        /// (ein `^XF`-Format braucht sein `^DF`, `^XG` seine Grafik).
        public func withoutClockFormats(characters: ControlCharacters) -> Segment {
            let (stripped, removed) = PacedJobPlan.removingStaleCommands(from: data, characters: characters,
                                                                         calibration: false)
            guard !removed.isEmpty else { return self }
            var result = shiftingRanges { position in
                -removed.filter { $0.upperBound <= position }.reduce(0) { $0 + $1.count }
            }
            result.data = stripped
            return result
        }
    }

    public var prologue: Data
    public var segments: [Segment]
    public var epilogue: Data
    /// Verwendete Steuerzeichen (übergeben oder erkannt).
    public var characters: ControlCharacters

    /// Gesamtzahl der Etiketten (Summe der Mengen aller Segmente).
    public var totalLabels: Int { segments.reduce(0) { $0 + $1.quantity } }

    public init(prologue: Data, segments: [Segment], epilogue: Data, characters: ControlCharacters) {
        self.prologue = prologue
        self.segments = segments
        self.epilogue = epilogue
        self.characters = characters
    }

    // MARK: - Etiketten nachdrucken

    /// Segment und Exemplar (beide 0-basiert) des Etiketts `number` (1-basiert, in Auftragsreihenfolge:
    /// alle Exemplare eines Formats nacheinander); `nil` außerhalb von 1…``totalLabels``.
    public func location(ofLabel number: Int) -> (segment: Int, copy: Int)? {
        guard number >= 1 else { return nil }
        var first = 1
        for (index, segment) in segments.enumerated() {
            if number < first + segment.quantity { return (index, number - first) }
            first += segment.quantity
        }
        return nil
    }

    /// Die letzten `count` von `completed` fertigen Etiketten (1-basiert, aufsteigend) – die Auswahl für
    /// „Nach Papier- oder Farbbandende zusätzlich nachdrucken“ (`PrintSettings.reprintAfterError`).
    public static func lastLabels(_ count: Int, of completed: Int) -> [Int] {
        let count = min(max(0, count), max(0, completed))
        guard count > 0 else { return [] }
        return Array((completed - count + 1)...completed)
    }

    /// Formate zum Nachdrucken der Etiketten `numbers` (1-basiert; doppelte und ungültige werden
    /// verworfen) in Auftragsreihenfolge: je Etikett sein Format mit Menge 1; aufeinanderfolgende
    /// Etiketten desselben `^PQ`-Formats werden zu einem Format mit der passenden Menge zusammengefasst
    /// (``Segment/forReprint(quantity:)``: ohne Pause, im Schneidemodus geschnitten).
    /// Serialisierte Felder (`^SN`/`^SF`) beginnen dabei wieder mit dem Startwert des Formats. Formate,
    /// die nur die Uhr stellen (`^ST`), entfallen (``Segment/withoutClockFormats(characters:)``).
    public func reprintSegments(forLabels numbers: [Int]) -> [Segment] {
        let sorted = Set(numbers).sorted()
        var result: [Segment] = []
        var current: (segment: Int, count: Int, lastCopy: Int)?
        func flush() {
            guard let group = current else { return }
            result.append(segments[group.segment].forReprint(quantity: group.count).withoutClockFormats(characters: characters))
            current = nil
        }
        for number in sorted {
            guard let place = location(ofLabel: number) else { continue }
            if let group = current, group.segment == place.segment, group.lastCopy + 1 == place.copy {
                current = (group.segment, group.count + 1, place.copy)
            } else {
                flush()
                current = (place.segment, 1, place.copy)
            }
        }
        flush()
        return result
    }

    /// Daten eines einzelnen Etiketts zum Anzeigen oder Nachdrucken: Kopf (Einstellungen, Downloads)
    /// und das Format des Etiketts mit Menge 1 (``Segment/forReprint(quantity:)``: ohne Pause, im
    /// Schneidemodus geschnitten und ausgegeben).
    public func labelData(_ number: Int) -> Data? {
        guard let place = location(ofLabel: number) else { return nil }
        return prologue + segments[place.segment].forReprint(quantity: 1).data
    }

    /// Entfernt aus `data` nicht druckende Formate mit `^ST` (Uhr stellen) und – mit `calibration` –
    /// die Steuerbefehle `~JC` (Kalibrieren) und `~JR` (Neustart) außerhalb von Formaten, jeweils samt
    /// folgendem Zeilenende. Liefert die neuen Daten und die entfernten Byte-Bereiche (in `data`).
    public static func removingStaleCommands(from data: Data, characters: ControlCharacters,
                                             calibration: Bool) -> (data: Data, removed: [Range<Int>]) {
        let chars = characters.clamped()
        let bytes = [UInt8](data)
        let fp = chars.formatPrefix
        let cp = chars.controlPrefix
        func lineEnd(_ start: Int) -> Int {
            var end = start
            if end < bytes.count, bytes[end] == 0x0D { end += 1 }
            if end < bytes.count, bytes[end] == 0x0A { end += 1 }
            return end
        }
        var removed: [Range<Int>] = []
        var index = 0
        scan: while index < bytes.count {
            let byte = bytes[index]
            if byte == cp {
                if let end = binaryDownloadEnd(bytes, at: index, delimiter: chars.delimiter) {
                    index = end
                    continue
                }
                if calibration, matches(bytes, index + 1, "JC") || matches(bytes, index + 1, "JR") {
                    let end = lineEnd(index + 3)
                    removed.append(index..<end)
                    index = end
                    continue
                }
                index += 1
                continue
            }
            guard byte == fp, matches(bytes, index + 1, "XA") else {
                index += 1
                continue
            }
            guard let format = scanFormat(bytes, from: index, characters: chars) else { break scan }
            if !format.prints && format.setsClock {
                let end = lineEnd(format.end)
                removed.append(index..<end)
                index = end
            } else {
                index = format.end
            }
        }
        guard !removed.isEmpty else { return (data, []) }
        var result = [UInt8]()
        result.reserveCapacity(bytes.count)
        var cursor = 0
        for range in removed {
            result.append(contentsOf: bytes[cursor..<range.lowerBound])
            cursor = range.upperBound
        }
        result.append(contentsOf: bytes[cursor...])
        return (Data(result), removed)
    }

    // MARK: - Zerlegen

    /// Zerlegt einen ZPL-Auftrag. Ohne `characters` werden die Steuerzeichen erkannt.
    /// Die Teile ergeben aneinandergehängt wieder genau `data`.
    public static func split(_ data: Data, characters: ControlCharacters? = nil) -> PacedJobPlan {
        let chars = (characters ?? detectCharacters(in: data)).clamped()
        let bytes = [UInt8](data)
        let fp = chars.formatPrefix
        let cp = chars.controlPrefix
        var segments: [Segment] = []
        var prologueEnd: Int?
        var segmentStart = 0
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == cp, let end = binaryDownloadEnd(bytes, at: index, delimiter: chars.delimiter) {
                index = end
                continue
            }
            guard byte == fp, matches(bytes, index + 1, "XA") else {
                index += 1
                continue
            }
            if prologueEnd == nil {
                prologueEnd = index
                segmentStart = index
            }
            guard let format = scanFormat(bytes, from: index, characters: chars) else {
                // Format ohne ^XZ: bleibt im Rest.
                break
            }
            index = format.end
            if format.prints {
                let segment = Segment(data: Data(bytes[segmentStart..<format.end]), quantity: format.quantity,
                                      quantityRange: format.quantityRange, quantityCommand: format.quantityCommand,
                                      holdRange: format.holdRange)
                segments.append(segment.shiftingRanges { _ in -segmentStart })
                segmentStart = format.end
            }
        }
        let headEnd = prologueEnd ?? bytes.count
        return PacedJobPlan(prologue: Data(bytes[0..<headEnd]), segments: segments,
                            epilogue: Data(bytes[max(headEnd, segmentStart)...]), characters: chars)
    }

    /// Erkennt die Steuerzeichen eines Auftrags: Formatpräfix `^`, wenn `^XA` vorkommt, sonst das
    /// Zeichen vor dem ersten `XA`, das auch vor einem späteren `XZ` steht. Steuerpräfix aus einer
    /// führenden `<c>JA`-Zeile bzw. dem Zeichen vor `HS`/`JA`/`SD`/`TA`/`JS`/`JC`/`DG`/`DY`, sonst `~`.
    /// Trennzeichen: `,` (aus dem Auftrag nicht sicher erkennbar).
    public static func detectCharacters(in data: Data) -> ControlCharacters {
        let bytes = [UInt8](data)
        var format: UInt8 = 0x5E
        if !contains(bytes, prefix: 0x5E, "XA") {
            for index in 0..<max(0, bytes.count - 2) where isPrefixCandidate(bytes[index]) && matches(bytes, index + 1, "XA") {
                if contains(bytes, prefix: bytes[index], "XZ", from: index + 3) {
                    format = bytes[index]
                    break
                }
            }
        }
        var control: UInt8 = 0x7E
        if !bytes.isEmpty, bytes[0] != format, isPrefixCandidate(bytes[0]), matches(bytes, 1, "JA") {
            control = bytes[0]
        } else if !contains(bytes, prefix: 0x7E, nil) {
            let names = ["HS", "JA", "SD", "TA", "JS", "JC", "DG", "DY"]
            outer: for index in 0..<max(0, bytes.count - 2) where bytes[index] != format && isPrefixCandidate(bytes[index]) {
                for name in names where matches(bytes, index + 1, name) {
                    // Nur am Zeilenanfang (Kopf des Auftrags), damit Text in Feldern nicht zählt.
                    if index == 0 || bytes[index - 1] == 0x0A || bytes[index - 1] == 0x0D {
                        control = bytes[index]
                        break outer
                    }
                }
            }
        }
        return ControlCharacters(formatPrefix: format, controlPrefix: control, delimiter: 0x2C)
    }

    // MARK: - Hilfen

    private struct ScannedFormat {
        var end: Int
        var prints: Bool
        var quantity: Int
        var quantityRange: Range<Int>?
        var quantityCommand: Segment.QuantityCommand?
        var holdRange: Range<Int>?
        /// Enthält `^ST` (Echtzeituhr stellen).
        var setsClock = false
    }

    /// Befehle, die ein Etikett drucken lassen.
    private static let printingCommands: Set<String> = ["FD", "FV", "GF", "GB", "GC", "GD", "GE", "GS", "XG", "IM", "XF"]

    /// Durchsucht ein Format ab `start` (`^XA`) bis einschließlich `^XZ`.
    private static func scanFormat(_ bytes: [UInt8], from start: Int, characters: ControlCharacters) -> ScannedFormat? {
        let fp = characters.formatPrefix
        var index = start + 3
        var prints = false
        var storesFormat = false
        var quantity = 1
        var quantityRange: Range<Int>?
        var quantityCommand: Segment.QuantityCommand?
        var holdRange: Range<Int>?
        var setsClock = false
        var inFieldData = false
        while index < bytes.count {
            guard bytes[index] == fp, index + 2 < bytes.count else {
                index += 1
                continue
            }
            let name = String(decoding: [upper(bytes[index + 1]), upper(bytes[index + 2])], as: UTF8.self)
            if name == "XZ" {
                return ScannedFormat(end: index + 3, prints: prints && !storesFormat, quantity: quantity,
                                     quantityRange: quantityRange, quantityCommand: quantityCommand,
                                     holdRange: holdRange, setsClock: setsClock)
            }
            if inFieldData && name != "FS" {
                // Innerhalb von ^FD … ^FS beendet nur ^FS (bzw. ^XZ) das Feld – andere Präfixe sind
                // dort nur bei ^FH-Kodierung üblich und zählen nicht als Befehl.
                index += 1
                continue
            }
            inFieldData = false
            if printingCommands.contains(name) { prints = true }
            switch name {
            case "DF":
                storesFormat = true
            case "ST":
                setsClock = true
            case "FD", "FV":
                inFieldData = true
            case "PQ":
                var cursor = index + 3
                while cursor < bytes.count, bytes[cursor] == 0x20 { cursor += 1 }
                let digitsStart = cursor
                while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) { cursor += 1 }
                if cursor > digitsStart, let value = Int(String(decoding: bytes[digitsStart..<cursor], as: UTF8.self)) {
                    quantity = max(1, min(value, 99_999_999))
                    quantityRange = digitsStart..<cursor
                }
                quantityCommand = quantityParameters(bytes, from: index + 3, characters: characters)
            case "XB" where holdRange == nil:
                var end = index + 3
                if end < bytes.count, bytes[end] == 0x0D { end += 1 }
                if end < bytes.count, bytes[end] == 0x0A { end += 1 }
                holdRange = index..<end
                index = end
                continue
            case "GF":
                if let end = binaryGraphicEnd(bytes, at: index, delimiter: characters.delimiter, prefixes: [fp, characters.controlPrefix]) {
                    index = end
                    continue
                }
            default:
                break
            }
            index += 3
        }
        return nil
    }

    /// Parameter von `^PQq,p,r,o,e` ab `start` (direkt nach „PQ“): bis zum nächsten Präfix bzw.
    /// Zeilenende, höchstens fünf.
    private static func quantityParameters(_ bytes: [UInt8], from start: Int,
                                           characters: ControlCharacters) -> Segment.QuantityCommand {
        var values: [String] = []
        var cursor = start
        var current: [UInt8] = []
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == characters.formatPrefix || byte == characters.controlPrefix || byte == 0x0D || byte == 0x0A {
                break
            }
            if byte == characters.delimiter {
                if values.count == 4 { break }
                values.append(String(decoding: current, as: UTF8.self))
                current.removeAll()
            } else {
                current.append(byte)
            }
            cursor += 1
        }
        values.append(String(decoding: current, as: UTF8.self))
        func number(_ index: Int) -> Int {
            guard index < values.count else { return 0 }
            let digits = values[index].trimmingCharacters(in: .whitespaces).prefix { ("0"..."9").contains($0) }
            return min(Int(digits) ?? 0, 99_999_999)
        }
        let override = values.count > 3 && values[3].trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("Y")
        return Segment.QuantityCommand(group: number(1), replicates: number(2), overridePause: override,
                                       parameters: start..<cursor, delimiter: characters.delimiter)
    }

    /// `^GF{a},{b},{c},{d},{daten}` mit Format `B`/`C`: Ende der Binärdaten (`b` Bytes nach dem
    /// vierten Trennzeichen), sonst `nil`.
    private static func binaryGraphicEnd(_ bytes: [UInt8], at start: Int, delimiter: UInt8, prefixes: [UInt8]) -> Int? {
        guard let header = fields(bytes, from: start + 3, count: 4, delimiter: delimiter, stopAt: prefixes) else { return nil }
        let format = header.fields[0].uppercased()
        guard format == "B" || format == "C", let total = Int(header.fields[1]), total >= 0 else { return nil }
        return min(bytes.count, header.dataStart + total)
    }

    /// `~DY{pfad},{format},{endung},{gesamt},{bytes je zeile},{daten}` mit Format `B`/`C`: Ende der
    /// Binärdaten, sonst `nil`.
    private static func binaryDownloadEnd(_ bytes: [UInt8], at start: Int, delimiter: UInt8) -> Int? {
        guard matches(bytes, start + 1, "DY"),
              let header = fields(bytes, from: start + 3, count: 5, delimiter: delimiter, stopAt: []) else { return nil }
        let format = header.fields[1].uppercased()
        guard format == "B" || format == "C", let total = Int(header.fields[3]), total >= 0 else { return nil }
        return min(bytes.count, header.dataStart + total)
    }

    /// Liest `count` Felder bis zum `count`-ten Trennzeichen (höchstens 128 Bytes Kopf).
    private static func fields(_ bytes: [UInt8], from start: Int, count: Int, delimiter: UInt8,
                               stopAt: [UInt8]) -> (fields: [String], dataStart: Int)? {
        var result: [String] = []
        var current: [UInt8] = []
        var index = start
        while index < bytes.count, index - start < 128 {
            let byte = bytes[index]
            if stopAt.contains(byte) { return nil }
            if byte == delimiter {
                result.append(String(decoding: current, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                current.removeAll()
                if result.count == count { return (result, index + 1) }
            } else {
                current.append(byte)
            }
            index += 1
        }
        return nil
    }

    private static func upper(_ byte: UInt8) -> UInt8 {
        (0x61...0x7A).contains(byte) ? byte - 0x20 : byte
    }

    private static func matches(_ bytes: [UInt8], _ index: Int, _ name: String) -> Bool {
        let name = Array(name.utf8)
        guard index >= 0, index + name.count <= bytes.count else { return false }
        for offset in 0..<name.count where upper(bytes[index + offset]) != name[offset] { return false }
        return true
    }

    /// Kommt `prefix` + `name` vor (bei `name == nil` nur das Präfix)?
    private static func contains(_ bytes: [UInt8], prefix: UInt8, _ name: String?, from start: Int = 0) -> Bool {
        guard start < bytes.count else { return false }
        for index in start..<bytes.count where bytes[index] == prefix {
            guard let name else { return true }
            if matches(bytes, index + 1, name) { return true }
        }
        return false
    }

    /// Mögliche Präfixzeichen: druckbares ASCII ohne Buchstaben, Ziffern und Leerzeichen.
    private static func isPrefixCandidate(_ byte: UInt8) -> Bool {
        ControlCharacters.validRange.contains(byte) && !(0x30...0x39).contains(byte)
            && !(0x41...0x5A).contains(byte) && !(0x61...0x7A).contains(byte)
    }
}
