import Foundation

/// Ziel der IPP-INFRA-Anfragen eines registrierten Druckers.
public struct INFRATarget: Sendable, Equatable {
    /// HTTP-Adresse, an die die IPP-Nachrichten gesendet werden.
    public var httpURL: URL
    /// `printer-uri` (`ipps://print.print.microsoft.com/printers/{cloudID}`).
    public var printerURI: String
    /// `output-device-uuid` (`urn:uuid:{cloudID}`).
    public var outputDeviceUUID: String
    public var cloudDeviceID: String

    public init(httpURL: URL, printerURI: String, outputDeviceUUID: String, cloudDeviceID: String) {
        self.httpURL = httpURL
        self.printerURI = printerURI
        self.outputDeviceUUID = outputDeviceUUID
        self.cloudDeviceID = cloudDeviceID
    }

    /// Ziel aus `print_svc_url` der Registrierung und der Cloud-Geräte-ID.
    ///
    /// * Endet die Adresse bereits auf `/printers/{id}`, wird sie unverändert verwendet, sonst
    ///   `/printers/{cloudID}` angehängt.
    /// * `printer-uri` übernimmt Host und Port; Schema `ipps` für HTTPS, `ipp` für HTTP (nur der
    ///   nachgebildete Dienst auf Loopback).
    public init?(printServiceURL: URL, cloudDeviceID: String) {
        let id = cloudDeviceID.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, let host = printServiceURL.host, let scheme = printServiceURL.scheme?.lowercased(),
              ["https", "http"].contains(scheme) else { return nil }
        var url = printServiceURL
        let path = url.path
        if !path.lowercased().contains("/printers/") {
            url = url.appendingPathComponent("printers").appendingPathComponent(id)
        }
        let ippScheme = scheme == "https" ? "ipps" : "ipp"
        let hostPart = host.contains(":") ? "[\(host)]" : host
        let portPart = printServiceURL.port.map { ":\($0)" } ?? ""
        self.init(httpURL: url, printerURI: "\(ippScheme)://\(hostPart)\(portPart)/printers/\(id)",
                  outputDeviceUUID: "urn:uuid:\(id.lowercased())", cloudDeviceID: id)
    }
}

/// Zustände eines Auftrags (`job-state`, RFC 8011 §5.3.7).
public enum IPPJobState: Int32, Sendable, Codable, Equatable {
    case pending = 3
    case pendingHeld = 4
    case processing = 5
    case processingStopped = 6
    case canceled = 7
    case aborted = 8
    case completed = 9

    /// Endzustand (canceled, aborted, completed)?
    public var isFinal: Bool { rawValue >= 7 }
}

/// Bausteine der INFRA-Anfragen (PWG 5100.18) mit den Pflichtattributen in fester Reihenfolge:
/// `attributes-charset`, `attributes-natural-language`, `printer-uri`, dann `output-device-uuid`
/// und die operationsspezifischen Attribute.
public enum INFRARequests {

    static func baseOperation(_ target: INFRATarget) -> [IPPAttribute] {
        [
            IPPAttribute("attributes-charset", .charset("utf-8")),
            IPPAttribute("attributes-natural-language", .language("en-us")),
            IPPAttribute("printer-uri", .uri(target.printerURI)),
            IPPAttribute("output-device-uuid", .uri(target.outputDeviceUUID)),
        ]
    }

    /// Get-Jobs mit `which-jobs=fetchable`.
    public static func getJobs(_ target: INFRATarget, requestID: UInt32, whichJobs: String = "fetchable") -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("which-jobs", .keyword(whichJobs)))
        operation.append(IPPAttribute("requested-attributes", [.keyword("job-id"), .keyword("job-state"),
                                                               .keyword("job-name")]))
        return IPPMessage(operation: .getJobs, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Get-Job-Attributes eines Cloud-Auftrags (Abbruch in der Cloud erkennen).
    public static func getJobAttributes(_ target: INFRATarget, jobID: Int32, requestID: UInt32) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("job-id", .integer(jobID)))
        operation.append(IPPAttribute("requested-attributes", [.keyword("job-state"), .keyword("job-state-reasons")]))
        return IPPMessage(operation: .getJobAttributes, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Fetch-Job.
    public static func fetchJob(_ target: INFRATarget, jobID: Int32, requestID: UInt32) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("job-id", .integer(jobID)))
        return IPPMessage(operation: .fetchJob, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Acknowledge-Job (`fetch-status-code` nur bei einer Ablehnung).
    public static func acknowledgeJob(_ target: INFRATarget, jobID: Int32, requestID: UInt32,
                                      fetchStatusCode: UInt16? = nil) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("job-id", .integer(jobID)))
        if let fetchStatusCode {
            operation.append(IPPAttribute("fetch-status-code", .enumValue(Int32(fetchStatusCode))))
        }
        return IPPMessage(operation: .acknowledgeJob, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Fetch-Document (erstes Dokument).
    public static func fetchDocument(_ target: INFRATarget, jobID: Int32, documentNumber: Int32 = 1,
                                     requestID: UInt32) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("job-id", .integer(jobID)))
        operation.append(IPPAttribute("document-number", .integer(documentNumber)))
        return IPPMessage(operation: .fetchDocument, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Update-Job-Status mit `output-device-job-state`, `…-reasons` und `…-message`.
    public static func updateJobStatus(_ target: INFRATarget, jobID: Int32, state: IPPJobState,
                                       reasons: [String], message: String?, requestID: UInt32) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("job-id", .integer(jobID)))
        var job = [IPPAttribute("output-device-job-state", .enumValue(state.rawValue))]
        let keywords = reasons.isEmpty ? ["none"] : reasons
        job.append(IPPAttribute("output-device-job-state-reasons", keywords.map { .keyword($0) }))
        if let message, !message.isEmpty {
            job.append(IPPAttribute("output-device-job-state-message", .text(message)))
        }
        return IPPMessage(operation: .updateJobStatus, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation),
                                   IPPGroup(tag: .job, attributes: job)])
    }

    /// Update-Output-Device-Attributes mit den Fähigkeiten und dem Zustand des Druckers.
    public static func updateOutputDeviceAttributes(_ target: INFRATarget, attributes: [IPPAttribute],
                                                    requestID: UInt32) -> IPPMessage {
        IPPMessage(operation: .updateOutputDeviceAttributes, requestID: requestID,
                   groups: [IPPGroup(tag: .operation, attributes: baseOperation(target)),
                            IPPGroup(tag: .printer, attributes: attributes)])
    }

    /// Create-Printer-Subscriptions (`ippget`, `job-fetchable`) – experimentell.
    public static func createPrinterSubscriptions(_ target: INFRATarget, requestID: UInt32,
                                                  leaseSeconds: Int32 = 3600) -> IPPMessage {
        let subscription = [
            IPPAttribute("notify-pull-method", .keyword("ippget")),
            IPPAttribute("notify-events", [.keyword("job-fetchable"), .keyword("job-state-changed")]),
            IPPAttribute("notify-lease-duration", .integer(leaseSeconds)),
        ]
        return IPPMessage(operation: .createPrinterSubscriptions, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: baseOperation(target)),
                                   IPPGroup(tag: .subscription, attributes: subscription)])
    }

    /// Get-Notifications (`notify-wait`) – experimentell.
    public static func getNotifications(_ target: INFRATarget, subscriptionIDs: [Int32], sequenceNumbers: [Int32],
                                        wait: Bool, requestID: UInt32) -> IPPMessage {
        var operation = baseOperation(target)
        operation.append(IPPAttribute("notify-subscription-ids", subscriptionIDs.map { .integer($0) }))
        if !sequenceNumbers.isEmpty {
            operation.append(IPPAttribute("notify-sequence-numbers", sequenceNumbers.map { .integer($0) }))
        }
        operation.append(IPPAttribute("notify-wait", .boolean(wait)))
        return IPPMessage(operation: .getNotifications, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }

    /// Get-Job-Attributes an das lokale CUPS (`requesting-user-name root`).
    public static func localGetJobAttributes(jobURI: String, requestID: UInt32,
                                             requestingUser: String = "root") -> IPPMessage {
        let operation = [
            IPPAttribute("attributes-charset", .charset("utf-8")),
            IPPAttribute("attributes-natural-language", .language("en-us")),
            IPPAttribute("job-uri", .uri(jobURI)),
            IPPAttribute("requesting-user-name", .name(requestingUser)),
            IPPAttribute("requested-attributes", [.keyword("job-state"), .keyword("job-state-reasons"),
                                                  .keyword("job-printer-state-reasons")]),
        ]
        return IPPMessage(operation: .getJobAttributes, requestID: requestID,
                          groups: [IPPGroup(tag: .operation, attributes: operation)])
    }
}

/// Ausgewertete Antworten.
public enum INFRAResponses {

    /// Ein Eintrag aus Get-Jobs.
    public struct JobSummary: Sendable, Equatable {
        public var jobID: Int32
        public var state: IPPJobState?
        public var name: String?
    }

    /// Aufträge aus einer Get-Jobs-Antwort (eine Job-Gruppe je Auftrag).
    public static func jobs(in message: IPPMessage) -> [JobSummary] {
        message.groups(.job).compactMap { group in
            guard let id = group["job-id"]?.value?.intValue else { return nil }
            let state = group["job-state"]?.value?.intValue.flatMap { IPPJobState(rawValue: Int32($0)) }
            return JobSummary(jobID: Int32(id), state: state, name: group["job-name"]?.value?.stringValue)
        }
    }

    /// Angaben aus Fetch-Job.
    public struct JobTicket: Sendable, Equatable {
        public var jobID: Int32
        public var name: String
        public var copies: Int
        public var user: String
        public var documentFormat: String?
    }

    /// Wertet eine Fetch-Job-Antwort aus (fehlende Angaben: 1 Kopie, unbenannt).
    public static func ticket(in message: IPPMessage, jobID: Int32) -> JobTicket {
        let job = message.group(.job) ?? IPPGroup(tag: .job, attributes: [])
        func string(_ name: String) -> String? {
            let text = job[name]?.value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        let copies = job["copies"]?.value?.intValue ?? job["copies-actual"]?.value?.intValue ?? 1
        return JobTicket(
            jobID: jobID,
            name: string("job-name") ?? "Universal Print \(jobID)",
            copies: min(max(copies, 1), 999),
            user: string("job-originating-user-name") ?? string("job-originating-user-uri") ?? "",
            documentFormat: string("document-format") ?? string("document-format-supplied")
        )
    }

    /// `document-format` einer Fetch-Document-Antwort (Operation- oder Dokumentgruppe).
    public static func documentFormat(in message: IPPMessage) -> String? {
        message.attribute("document-format", in: .operation)?.value?.stringValue
            ?? message.attribute("document-format", in: .document)?.value?.stringValue
    }

    /// `job-state` (und Gründe) aus Get-Job-Attributes.
    public static func jobState(in message: IPPMessage) -> (state: IPPJobState?, reasons: [String]) {
        let group = message.group(.job)
        let state = group?["job-state"]?.value?.intValue.flatMap { IPPJobState(rawValue: Int32($0)) }
        let reasons = (group?["job-state-reasons"]?.values ?? []).compactMap(\.stringValue)
            + (group?["job-printer-state-reasons"]?.values ?? []).compactMap(\.stringValue)
        return (state, reasons)
    }
}
