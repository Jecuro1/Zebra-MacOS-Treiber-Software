import Foundation

/// Fehler der Universal-Print-Brücke. Die Beschreibungen sind deutsch und enthalten nie Token,
/// Gerätecodes oder Schlüssel.
public enum CloudError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    /// Netzwerkfehler (keine Verbindung, Zeitüberschreitung …).
    case network(String)
    /// Ziel nicht erlaubt (kein HTTPS bzw. Klartext außerhalb von Loopback).
    case insecureEndpoint(String)
    /// Unerwarteter HTTP-Status.
    case http(status: Int, message: String)
    /// OAuth-Fehler (`error`, `error_description`).
    case oauth(code: String, message: String)
    /// Der Gerätecode ist abgelaufen, bevor sich ein Administrator angemeldet hat.
    case deviceCodeExpired
    /// Die Anmeldung wurde abgelehnt.
    case authorizationDeclined
    /// Die Registrierung ist ungültig (Gerätezertifikat abgelehnt) – neu registrieren.
    case registrationInvalid(String)
    /// Registrierung fehlgeschlagen (`device_already_exists`, `invalid_registration_id` …).
    case registrationFailed(code: String, message: String)
    /// Zeitüberschreitung beim Warten auf die Registrierung.
    case registrationTimeout
    /// Antwort konnte nicht gelesen werden.
    case invalidResponse(String)
    /// IPP-Fehlerstatus.
    case ipp(status: UInt16, message: String)
    /// Ungültige Konfiguration.
    case configuration(String)
    /// Kryptografie (Schlüssel, Signatur).
    case crypto(String)
    /// Lokaler Druck (CUPS).
    case printing(String)
    /// Dateien unter dem Zustandsordner.
    case storage(String)

    public var description: String {
        switch self {
        case .network(let message):
            return "Netzwerkfehler: \(message)"
        case .insecureEndpoint(let url):
            return "Unsichere Adresse abgelehnt (nur HTTPS erlaubt): \(CloudError.redactedURL(url))"
        case .http(let status, let message):
            return message.isEmpty ? "Der Server antwortete mit HTTP \(status)." : "HTTP \(status): \(message)"
        case .oauth(let code, let message):
            return message.isEmpty ? "Anmeldung fehlgeschlagen (\(code))." : "Anmeldung fehlgeschlagen (\(code)): \(message)"
        case .deviceCodeExpired:
            return "Der Anmeldecode ist abgelaufen. Bitte die Registrierung neu starten."
        case .authorizationDeclined:
            return "Die Anmeldung wurde abgelehnt."
        case .registrationInvalid(let message):
            return "Die Registrierung ist ungültig und muss erneuert werden. \(message)"
                .trimmingCharacters(in: .whitespaces)
        case .registrationFailed(let code, let message):
            if code == "device_already_exists" {
                return "Dieses Gerät ist bereits registriert (device_already_exists). Bitte die Registrierung neu starten."
            }
            return message.isEmpty ? "Registrierung fehlgeschlagen (\(code))." : "Registrierung fehlgeschlagen (\(code)): \(message)"
        case .registrationTimeout:
            return "Zeitüberschreitung beim Warten auf die Registrierung."
        case .invalidResponse(let message):
            return "Ungültige Antwort des Servers: \(message)"
        case .ipp(let status, let message):
            let code = String(format: "0x%04X", status)
            return message.isEmpty ? "IPP-Fehler \(code)." : "IPP-Fehler \(code): \(message)"
        case .configuration(let message):
            return message
        case .crypto(let message):
            return "Kryptografiefehler: \(message)"
        case .printing(let message):
            return "Druckfehler: \(message)"
        case .storage(let message):
            return "Speicherfehler: \(message)"
        }
    }

    public var errorDescription: String? { description }

    /// HTTP-Status, falls der Fehler einer ist (für die Rückzugsstrategie).
    public var httpStatus: Int? {
        if case .http(let status, _) = self { return status }
        return nil
    }

    /// URL ohne Abfrage (die Abfrage kann Kennungen enthalten).
    static func redactedURL(_ text: String) -> String {
        guard var components = URLComponents(string: text) else { return text }
        components.query = nil
        components.fragment = nil
        return components.string ?? text
    }
}
