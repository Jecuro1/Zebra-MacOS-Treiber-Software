import Foundation
import LabelWerkCore

/// Abgleich der verwalteten Drucker mit den Druckern der App (§A4.3) – auf einfachen Werttypen,
/// damit er ohne `SavedPrinter` testbar ist.
public enum ManagedReconciler {

    /// Ein Drucker der App, wie ihn der Abgleich sieht.
    public struct ExistingPrinter: Equatable, Sendable {
        public var id: UUID
        /// `ManagedOrigin.managedID` (`nil` bei Benutzerdruckern).
        public var managedID: String?
        /// Host der Netzwerkverbindung (`nil` bei USB, Bluetooth …).
        public var host: String?
        /// Port der Netzwerkverbindung (`nil` = 9100).
        public var port: Int?
        public var isManaged: Bool

        public init(id: UUID, managedID: String? = nil, host: String? = nil, port: Int? = nil, isManaged: Bool = false) {
            self.id = id
            self.managedID = managedID
            self.host = host
            self.port = port
            self.isManaged = isManaged
        }
    }

    /// Schritt des Abgleichs.
    public enum ManagedAction: Equatable, Sendable {
        /// Neuer verwalteter Drucker mit der UUID aus ``ManagedIdentity/printerUUID(managedID:)``.
        case create(ManagedPrinter, uuid: UUID)
        /// Vorhandener verwalteter Drucker (gleiche `ID`).
        case update(existingID: UUID, ManagedPrinter)
        /// Benutzerdrucker mit demselben Gerät (`host:port`) wird verwaltet und behält UUID und Verlauf.
        case adopt(existingID: UUID, ManagedPrinter)
        /// Verwalteter Drucker, der nicht mehr in der Konfiguration steht.
        case unmanage(existingID: UUID)
    }

    /// Plant den Abgleich. `managed == nil` und `[]` bedeuten beide „keine verwalteten Drucker“: Alle
    /// verwalteten Drucker werden ``ManagedAction/unmanage(existingID:)`` (nicht aufrufen, wenn
    /// ``ManagedConfiguration/keepsPreviousPrinters`` gesetzt ist).
    ///
    /// Regeln: zuerst nach `managedID` (ohne Groß-/Kleinschreibung), dann für Benutzerdrucker nach
    /// normalisiertem `host:port` (``QueueAdoption/normalizedHost(_:)``, Port ohne Angabe 9100). Gibt es
    /// mehrere Benutzerdrucker für dasselbe Gerät, wird der erste in Listenreihenfolge übernommen; die
    /// übrigen bleiben unverwaltet. Reihenfolge des Ergebnisses: die Konfiguration, danach `unmanage`.
    public static func plan(managed: [ManagedPrinter]?, existing: [ExistingPrinter]) -> [ManagedAction] {
        let printers = managed ?? []
        var actions: [ManagedAction] = []
        var claimed = Set<UUID>()
        for printer in printers {
            if let match = existing.first(where: { candidate in
                !claimed.contains(candidate.id) && candidate.isManaged
                    && candidate.managedID?.caseInsensitiveCompare(printer.id) == .orderedSame
            }) {
                claimed.insert(match.id)
                actions.append(.update(existingID: match.id, printer))
                continue
            }
            let wanted = deviceKey(host: printer.host, port: printer.port)
            if let wanted, let match = existing.first(where: { candidate in
                !claimed.contains(candidate.id) && !candidate.isManaged
                    && deviceKey(host: candidate.host, port: candidate.port) == wanted
            }) {
                claimed.insert(match.id)
                actions.append(.adopt(existingID: match.id, printer))
                continue
            }
            let uuid = ManagedIdentity.printerUUID(managedID: printer.id)
            // Liegt die abgeleitete UUID schon bei einem anderen Drucker (äußerst unwahrscheinlich),
            // wird sie trotzdem verwendet – die App ersetzt dann nur den verwalteten Teil.
            actions.append(.create(printer, uuid: uuid))
        }
        for candidate in existing where candidate.isManaged && !claimed.contains(candidate.id) {
            actions.append(.unmanage(existingID: candidate.id))
        }
        return actions
    }

    /// `host:port` für den Vergleich (Host normalisiert, Port ohne Angabe 9100); `nil` ohne Host.
    public static func deviceKey(host: String?, port: Int?) -> String? {
        guard let host, let normalized = QueueAdoption.normalizedHost(host), !normalized.isEmpty else { return nil }
        return "\(normalized)|\(port ?? QueueAdoption.rawPort)"
    }
}

/// Kurzform von ``ManagedReconciler/ManagedAction`` (beide Schreibweisen aus dem Entwurf §A3 gelten).
public typealias ManagedAction = ManagedReconciler.ManagedAction
/// Kurzform von ``ManagedReconciler/ExistingPrinter``.
public typealias ManagedExistingPrinter = ManagedReconciler.ExistingPrinter
