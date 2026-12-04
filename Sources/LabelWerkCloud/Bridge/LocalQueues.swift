import Foundation
import LabelWerkKit

/// Eine LabelWerk-Warteschlange dieses Macs, die veröffentlicht werden kann.
public struct PublishedQueueCandidate: Sendable, Equatable {
    public var name: String
    public var description: String
    public var deviceURI: String
    public var labelSize: QueueLabelSize?
    public var dpi: Int
    /// `*lwModel` der PPD (z. B. `zd421t`).
    public var model: String?
    /// CUPS `printer-state` (3 bereit, 4 druckt, 5 angehalten).
    public var state: Int32
    public var stateReasons: [String]
    public var isAcceptingJobs: Bool

    public init(name: String, description: String, deviceURI: String, labelSize: QueueLabelSize?, dpi: Int = 203,
                model: String? = nil, state: Int32 = 3, stateReasons: [String] = [], isAcceptingJobs: Bool = true) {
        self.name = name
        self.description = description
        self.deviceURI = deviceURI
        self.labelSize = labelSize
        self.dpi = dpi
        self.model = model
        self.state = state
        self.stateReasons = stateReasons
        self.isAcceptingJobs = isAcceptingJobs
    }

    /// `printer-make-and-model` für Universal Print, z. B. „Zebra ZD421t (LabelWerk)“.
    public var makeAndModel: String {
        if let model, let entry = ModelCatalog.shared.model(id: model) {
            return "\(entry.displayName) (LabelWerk)"
        }
        return "Zebra (LabelWerk)"
    }

    /// Als Cloud-Drucker (ohne Größe: 4 × 6 Zoll als Rückfall).
    public func publishedQueue(displayName: String? = nil) -> PublishedQueue {
        PublishedQueue(queueName: name, displayName: displayName ?? description, makeAndModel: makeAndModel,
                       labelSize: labelSize ?? QueueLabelSize(widthMM: 101.6, heightMM: 152.4), dpi: dpi,
                       printerState: state, stateReasons: stateReasons, isAcceptingJobs: isAcceptingJobs)
    }

    /// „57 × 32 mm“.
    public var sizeText: String? {
        labelSize.map { LabelSizing.sizeText(widthMM: $0.widthMM, heightMM: $0.heightMM) }
    }
}

/// Listet die LabelWerk-Warteschlangen.
public protocol LocalQueueInspector: Sendable {
    func labelWerkQueues() async -> [PublishedQueueCandidate]
}

/// Liest CUPS über `lpstat -v`, `lpoptions -p` und die PPD unter `<ServerRoot>/ppd/<q>.ppd`.
public struct CUPSLocalQueueInspector: LocalQueueInspector {
    public var serverRoot: String

    public init(serverRoot: String? = nil) {
        let configured = ProcessInfo.processInfo.environment["CUPS_SERVERROOT"] ?? ""
        self.serverRoot = serverRoot ?? (configured.isEmpty ? "/etc/cups" : configured)
    }

    public func labelWerkQueues() async -> [PublishedQueueCandidate] {
        let lpstat = CommandRunner.locate("lpstat")
        guard let devices = try? await CommandRunner.run(lpstat, ["-v"], timeout: 15), devices.status == 0 else {
            return []
        }
        let lpoptions = CommandRunner.locate("lpoptions")
        var result: [PublishedQueueCandidate] = []
        for entry in CUPSQueueLister.parseLpstatV(devices.stdout) where !result.contains(where: { $0.name == entry.name }) {
            var options: [String: String] = [:]
            if let listed = try? await CommandRunner.run(lpoptions, ["-p", entry.name], timeout: 10), listed.status == 0 {
                options = CUPSQueueLister.parseLpoptions(listed.stdout)
            }
            let ppd = ppdText(queue: entry.name)
            if let candidate = CUPSLocalQueueInspector.candidate(name: entry.name, deviceURI: entry.uri,
                                                                 options: options, ppd: ppd) {
                result.append(candidate)
            }
        }
        return result
    }

    func ppdText(queue: String) -> String? {
        guard !queue.isEmpty, !queue.contains("/"), !queue.hasPrefix(".") else { return nil }
        return FileManager.default.contents(atPath: "\(serverRoot)/ppd/\(queue).ppd")
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// Wertet eine Warteschlange aus; `nil`, wenn sie nicht zu LabelWerk gehört
    /// (`labelwerk://`-URI, `*lwModel` in der PPD oder Name `LabelWerk_…`).
    public static func candidate(name: String, deviceURI: String, options: [String: String],
                                 ppd: String?) -> PublishedQueueCandidate? {
        let model = ppd.flatMap { QueuePPD.lwModel(in: $0) }
        let isLabelWerk = deviceURI.lowercased().hasPrefix("labelwerk://") || model != nil
            || name.hasPrefix("LabelWerk_") || options["lwLabelWidth"] != nil
        guard isLabelWerk else { return nil }
        var size: QueueLabelSize?
        if let width = options["lwLabelWidth"].flatMap(Double.init), let height = options["lwLabelHeight"].flatMap(Double.init),
           width > 0, height > 0 {
            size = QueueLabelSize(widthMM: width / 100, heightMM: height / 100)
        } else if let ppd {
            let keyword = options["PageSize"] ?? options["media"] ?? QueuePPD.defaultPageSize(in: ppd)
            if let keyword, let dimension = QueuePPD.paperDimension(of: keyword, in: ppd) {
                size = QueueLabelSize(widthMM: (dimension.width / 72 * 25.4 * 10).rounded() / 10,
                                      heightMM: (dimension.height / 72 * 25.4 * 10).rounded() / 10)
            }
        }
        let dpi = ppd.flatMap { QueuePPD.resolutionDPI(in: $0) } ?? 203
        let reasons = (options["printer-state-reasons"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "none" }
        let state = options["printer-state"].flatMap { Int32($0) } ?? 3
        let accepting = options["printer-is-accepting-jobs"].map { $0.lowercased() != "false" } ?? true
        let description = options["printer-info"].flatMap { $0.isEmpty ? nil : $0 } ?? name
        return PublishedQueueCandidate(name: name, description: description, deviceURI: deviceURI, labelSize: size,
                                       dpi: dpi, model: model, state: state, stateReasons: reasons,
                                       isAcceptingJobs: accepting)
    }
}

/// Feste Liste (Tests).
public struct StaticQueueInspector: LocalQueueInspector {
    public var queues: [PublishedQueueCandidate]
    public init(_ queues: [PublishedQueueCandidate]) { self.queues = queues }
    public func labelWerkQueues() async -> [PublishedQueueCandidate] { queues }
}
