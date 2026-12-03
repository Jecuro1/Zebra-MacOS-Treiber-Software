import Foundation
import LabelWerkKit

/// Geräteoperationen des Dialogs „Druckeinstellungen“ (Wartung, „Vom Drucker lesen“, Testseite).
/// Nutzt ausschließlich die interne Schnittstelle von `PrinterSession` (`withClient`), damit Fehler
/// wie bei allen anderen Operationen abgefangen und als Hinweis angezeigt werden.
extension PrinterSession {
    /// Liest die Druckeinstellungen des Druckers (SGD, `PrinterClient.readPrintSettings`) und trägt
    /// die gemeldeten Werte in `base` ein. `nil` ohne Rückkanal, ohne Verbindung oder bei einem Fehler
    /// (der Hinweis wird – außer mit `quiet` – angezeigt).
    func readPrintSettings(into base: PrintSettings, quiet: Bool = false) async -> PrintSettings? {
        guard supportsStatus else {
            if !quiet {
                app?.toast(tr("Werte können nicht gelesen werden"),
                           message: tr("Diese Verbindung kann keine Werte lesen (nur Senden)."), style: .warning)
            }
            return nil
        }
        return await withClient(tr("Druckeinstellungen werden gelesen …"), quiet: quiet) { client in
            try await client.readPrintSettings(into: base)
        }
    }

    /// „Etikett einmessen“ ist möglich: ZPL-Drucker mit Rückkanal (`PrinterClient.measureMedia`), kein
    /// LabelWerk-Auftrag läuft oder wartet und kein Einmessen läuft schon (``hasPrintJobActivity``).
    var canMeasureMedia: Bool { supportsStatus && saved.language == .zpl && !hasPrintJobActivity }

    /// Ein Druckauftrag (oder ein Einmessen) dieser Sitzung läuft oder wartet in der Kette
    /// (``printJob``, ``printJobTail``, ``queuedPrintJobs``). Ein schrittweise gesendeter Auftrag sieht
    /// zwischen zwei Abschnitten bzw. beim Warten auf neues Papier für `~HS` wie „frei“ aus – deshalb
    /// zählt hier der Zustand der App, nicht die Antwort des Druckers.
    var hasPrintJobActivity: Bool { printJob != nil || printJobTail != nil || queuedPrintJobs > 0 }

    /// „Etikett einmessen“: Medienkalibrierung (`~JC`) – der Drucker schiebt einige Etiketten vor und
    /// misst die Etikettenlänge; danach wird die gemessene Größe gelesen (`PrinterClient.measureMedia`).
    /// Die Breite ist die eingestellte Druckbreite, nicht gemessen. Eine Länge außerhalb der Grenzen des
    /// Modells (`LabelSizing.Limits`) gilt als Fehlmessung. Liefert bei Fehlern einen deutschen Text mit
    /// der Ursache (Papier leer, Druckkopf offen, keine Antwort …) – ohne eigenen Hinweis, den zeigt der
    /// Aufrufer.
    ///
    /// Läuft oder wartet ein Druckauftrag dieser Sitzung, wird nicht eingemessen (`.busy`). Das Einmessen
    /// selbst steht in der Kette der Druckaufträge (``printJobTail``): Aufträge, die währenddessen kommen,
    /// warten, bis `~JC` fertig ist. Aufträge, die ein anderer Prozess (CUPS-Backend) direkt an den
    /// Drucker schickt, erkennt nur die Statusabfrage (`~HS`) vor dem Einmessen – zwischen zwei Abfragen
    /// ist der Client frei, solche Aufträge können sich also mit dem Einmessen überschneiden.
    func measureMedia() async -> Result<DetectedMedia, MediaMeasurementFailure> {
        guard supportsStatus, saved.language == .zpl else {
            let message = saved.language == .zpl
                ? tr("Diese Verbindung kann keine Werte lesen (nur Senden).")
                : tr("Etiketten lassen sich nur mit ZPL einmessen.")
            return .failure(MediaMeasurementFailure(message: message))
        }
        guard !hasPrintJobActivity else {
            return .failure(MediaMeasurementFailure(message: Self.measurementMessage(MediaMeasurementError.busy)))
        }
        let run = Task { @MainActor [weak self] () -> Result<DetectedMedia, MediaMeasurementFailure> in
            guard let self else {
                return .failure(MediaMeasurementFailure(
                    message: tr("Keine Verbindung zum Drucker. Bitte Verbindung prüfen und erneut versuchen.")))
            }
            return await self.performMeasurement()
        }
        let tail = Task<Void, Never> { _ = await run.value }
        printJobTail = tail
        let result = await run.value
        if printJobTail == tail { printJobTail = nil }
        return result
    }

    private func performMeasurement() async -> Result<DetectedMedia, MediaMeasurementFailure> {
        // Während der Messung meldet der Drucker kurzzeitig z. B. „Etiketten leer“ – keine Alarme.
        muteAlertNotifications(for: 45)
        let outcome: Result<DetectedMedia, Error>? = await withClient(tr("Etikett wird eingemessen …"),
                                                                      quiet: true) { client in
            do {
                return .success(try await client.measureMedia())
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failure(error)
            }
        }
        // Den Fehler meldet der Aufrufer – die folgende Statusabfrage soll ihn nicht doppelt melden.
        muteAlertNotifications(for: 5)
        Task { [weak self] in await self?.refreshStatus() }
        let result: Result<DetectedMedia, MediaMeasurementFailure>
        switch outcome {
        case .success(let media)?:
            let limits = LabelSizing.Limits(model: model)
            if limits.heightMM.contains(LabelSizing.rounded(media.heightMM)) {
                result = .success(media)
            } else {
                let length = media.heightMM.formatted(.number.precision(.fractionLength(0...2)))
                result = .failure(MediaMeasurementFailure(
                    message: tr("Der Drucker hat eine unplausible Länge gemessen (%@ mm) – bitte mit dem Lineal messen und von Hand eingeben.",
                                length)))
            }
        case .failure(let error)?:
            result = .failure(MediaMeasurementFailure(message: Self.measurementMessage(error)))
        case nil:
            result = .failure(MediaMeasurementFailure(message: lastError ?? tr("Keine Verbindung zum Drucker. Bitte Verbindung prüfen und erneut versuchen.")))
        }
        var failureMessage: String?
        if case .failure(let failure) = result { failureMessage = failure.message }
        app?.record(JobRecord(printerID: id, printerName: displayName,
                              title: failureMessage == nil ? tr("Etikett eingemessen") : tr("Einmessen fehlgeschlagen"),
                              kind: .action, labels: 0, bytes: 0, success: failureMessage == nil,
                              message: failureMessage))
        return result
    }

    /// Ursache eines fehlgeschlagenen Einmessens als Hinweistext.
    static func measurementMessage(_ error: Error) -> String {
        guard let error = error as? MediaMeasurementError else { return describe(error) }
        switch error {
        case .paperOut:
            return tr("Papier leer – der Drucker hat keine Etiketten gefunden. Etiketten einlegen, Druckkopf schließen und erneut einmessen.")
        case .headOpen:
            return tr("Druckkopf offen – bitte schließen und erneut einmessen.")
        case .noResponse:
            return tr("Keine Antwort vom Drucker – Verbindung prüfen und erneut versuchen.")
        case .timedOut:
            return tr("Keine Antwort – der Drucker ist nach dem Einmessen nicht rechtzeitig wieder bereit geworden.")
        case .paused:
            return tr("Der Drucker ist pausiert – bitte fortsetzen und erneut einmessen.")
        case .busy:
            return tr("Der Drucker druckt gerade – nach dem Auftrag erneut einmessen.")
        case .ribbonOut:
            return tr("Farbband leer – bitte ein neues Farbband einlegen und erneut einmessen.")
        case .continuousMedia:
            return tr("Der Drucker ist auf Endlosmaterial eingestellt – es gibt keine Etikettenlänge zu messen.")
        case .noLength:
            return tr("Der Drucker hat keine Etikettenlänge gemeldet – bitte mit dem Lineal messen und von Hand eingeben.")
        case .unsupportedLanguage:
            return tr("Etiketten lassen sich nur mit ZPL einmessen.")
        case .notBidirectional:
            return tr("Diese Verbindung kann keine Werte lesen (nur Senden).")
        }
    }

    /// „Echtzeituhr (RTC) synchronisieren“: stellt die Uhr des Druckers auf die Ortszeit des Mac
    /// (ZPL `^ST`, EPL/CPCL SGD `rtc.date`/`rtc.time`).
    @discardableResult
    func syncClock() async -> Bool {
        let now = Date()
        let ok = await withClient(tr("Echtzeituhr wird synchronisiert …")) { client in
            try await client.syncClock(now: now, timeZone: .current)
        } != nil
        app?.record(JobRecord(printerID: id, printerName: displayName, title: tr("Echtzeituhr synchronisiert"),
                              kind: .action, labels: 0, bytes: 0, success: ok, message: ok ? nil : lastError))
        if ok {
            app?.toast(tr("Echtzeituhr synchronisiert"),
                       message: now.formatted(date: .abbreviated, time: .standard), style: .success)
        }
        return ok
    }

    /// „Testseite drucken“: rastert das LabelWerk-Testetikett in der Größe `widthMM` × `heightMM` und
    /// druckt es mit `settings` wie ein Programm über den Treiber – also mit Drehung, Spiegeln, Invers,
    /// Rasterung, eigenen Befehlen und „Aufträge vor dem Drucken abbrechen“ (inklusive Wartezeit).
    @discardableResult
    func printTestPage(settings: PrintSettings, widthMM: Double, heightMM: Double) async -> Bool {
        let resolution = self.resolution
        var width = max(64, resolution.dots(fromMM: widthMM))
        var height = max(64, resolution.dots(fromMM: heightMM))
        if let maxWidth = model?.printWidthDots(resolution), maxWidth > 0 { width = min(width, maxWidth) }
        // Bei 90°/270° liegt die Seite quer im Etikett; der Treiber dreht sie beim Kodieren zurück.
        if settings.clamped().effectiveRotation.isQuarterTurn { swap(&width, &height) }
        let pageWidth = width
        let pageHeight = height
        let subtitle = tr("Testseite – Druckeinstellungen")
        let image = await Task.detached(priority: .userInitiated) { () -> GrayImage? in
            let zpl = TestLabel.zpl(widthDots: pageWidth, heightDots: pageHeight, resolution: resolution,
                                    title: "LabelWerk", subtitle: subtitle)
            let interpreter = ZPLInterpreter(dotsPerMM: resolution.dotsPerMM, defaultWidthDots: pageWidth,
                                             defaultHeightDots: pageHeight)
            guard let label = interpreter.render(zpl).labels.first else { return nil }
            return SoftwareRasterizer.rasterize(label).toGrayImage()
        }.value
        guard let image, image.width > 0, image.height > 0 else {
            app?.toast(tr("Testseite konnte nicht erzeugt werden"), style: .error)
            return false
        }
        let title = tr("Testseite")
        let stock = self.stock
        let ok = await withClient(tr("Testseite wird gedruckt …")) { client in
            try await client.printImages([image], settings: settings, resolution: resolution, stock: stock, copies: 1)
        } != nil
        let preview = ok ? await Self.previewPNG(image: image) : nil
        app?.record(JobRecord(printerID: id, printerName: displayName, title: title, kind: .testLabel,
                              labels: ok ? 1 : 0, bytes: 0, success: ok, message: ok ? nil : lastError,
                              previewPNG: preview))
        if ok { app?.toast(tr("Testseite gedruckt"), message: displayName, style: .success) }
        return ok
    }
}

/// Fehlgeschlagenes „Etikett einmessen“ (``PrinterSession/measureMedia()``) mit Hinweistext.
struct MediaMeasurementFailure: Error, Equatable {
    let message: String
}
