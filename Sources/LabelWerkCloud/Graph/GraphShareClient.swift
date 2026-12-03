import Foundation

/// Optionale Schritte über Microsoft Graph: Freigabe anlegen, Drucker löschen. Beides braucht
/// eine frische Administrator-Anmeldung mit dem Graph-Bereich (alternativ im Universal-Print-Portal).
public struct GraphShareClient: Sendable {
    public let transport: any HTTPTransport
    public let endpoints: UPEndpoints

    public init(transport: any HTTPTransport, endpoints: UPEndpoints) {
        self.transport = transport
        self.endpoints = endpoints
    }

    /// Hinweis, wenn der Schritt im Portal erledigt werden muss.
    public static let portalHint = "Universal-Print-Portal: https://aka.ms/upportal"

    /// Legt eine Freigabe an und liefert ihre ID.
    public func createShare(printerID: String, displayName: String, allowAllUsers: Bool,
                            token: AdminToken) async throws -> String {
        let printer = endpoints.graph.appendingPathComponent("print/printers").appendingPathComponent(printerID)
        let body: [String: Any] = [
            "displayName": displayName,
            "allowAllUsers": allowAllUsers,
            "printer@odata.bind": printer.absoluteString,
        ]
        let request = HTTPRequest(
            method: "POST", url: endpoints.graph.appendingPathComponent("print/shares"),
            headers: ["Authorization": "Bearer \(token.accessToken)", "Content-Type": "application/json",
                      "Accept": "application/json"],
            body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]))
        let response = try await transport.send(request)
        guard response.isSuccess else { throw GraphShareClient.error(response) }
        return JSONValues.string(response.jsonObject?["id"]) ?? ""
    }

    /// Löscht den Drucker in Universal Print.
    public func deletePrinter(id: String, token: AdminToken) async throws {
        let request = HTTPRequest(
            method: "DELETE", url: endpoints.graph.appendingPathComponent("print/printers").appendingPathComponent(id),
            headers: ["Authorization": "Bearer \(token.accessToken)"])
        let response = try await transport.send(request)
        guard response.isSuccess || response.status == 404 else { throw GraphShareClient.error(response) }
    }

    static func error(_ response: HTTPResponse) -> CloudError {
        let error = response.jsonObject?["error"] as? [String: Any]
        let message = JSONValues.string(error?["message"]) ?? ""
        return .http(status: response.status, message: message)
    }
}
