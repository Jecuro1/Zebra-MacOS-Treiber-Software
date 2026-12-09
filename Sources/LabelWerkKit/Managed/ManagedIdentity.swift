import Foundation
import LabelWerkCore

/// Stabile Kennungen verwalteter Drucker und Etikettentypen: Sie hängen nur von der `ID` der IT ab,
/// nie vom Anzeigenamen – Umbenennen ändert weder UUID noch Warteschlange.
public enum ManagedIdentity {
    /// Namensraum der Drucker-UUIDs.
    public static let printerNamespace = "labelwerk.managed.printer:"
    /// Namensraum der Etikettentyp-UUIDs.
    public static let labelTypeNamespace = "labelwerk.managed.labeltype:"
    /// Präfix der Standard-Warteschlange `LabelWerk_<ID>`.
    public static let queuePrefix = "LabelWerk_"

    /// Namensbasierte UUID (RFC 9562, Version 8): die ersten 16 Bytes von SHA-256(`name`), Versions-
    /// Halbbyte 8, Variante `10`.
    public static func nameBasedUUID(_ name: String) -> UUID {
        var bytes = Array(SHA256Hasher.digest(Data(name.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// UUID eines verwalteten Druckers (`ID` ohne Groß-/Kleinschreibung).
    public static func printerUUID(managedID: String) -> UUID {
        nameBasedUUID(printerNamespace + managedID.lowercased())
    }

    /// UUID eines verwalteten Etikettentyps.
    public static func labelTypeUUID(printerManagedID: String, typeID: String) -> UUID {
        nameBasedUUID(labelTypeNamespace + printerManagedID.lowercased() + "/" + typeID.lowercased())
    }

    /// Standard-Warteschlange eines Druckers: `LabelWerk_<ID>` (bereinigt wie
    /// `CUPSService.sanitizedQueueName`).
    public static func defaultQueueName(managedID: String) -> String {
        sanitizedQueueName(queuePrefix + managedID)
    }

    /// Warteschlange eines Etikettentyps: der ausdrückliche `QueueName` bzw.
    /// `<Warteschlange des Druckers>_<Kürzel der ID>` (``LabelTypeQueueNaming``; die `ID` ist das
    /// Kürzel, damit der Name das Umbenennen übersteht).
    public static func labelTypeQueueName(printerQueue: String, type: ManagedLabelType) -> String {
        if let explicit = type.queueName, !explicit.isEmpty { return explicit }
        return LabelTypeQueueNaming.queueName(baseQueue: printerQueue, typeName: type.id, existing: [])
    }

    /// Gültiger CUPS-Warteschlangenname – derselbe Algorithmus wie `CUPSService.sanitizedQueueName`
    /// der App und `lwctl install`: nur `A–Z a–z 0–9 _ - .`, mehrfache `_` zusammengefasst, keine am
    /// Rand, höchstens 127 Zeichen.
    public static func sanitizedQueueName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-."))
        var result = ""
        for scalar in name.folding(options: [.diacriticInsensitive], locale: Locale(identifier: "de_DE")).unicodeScalars {
            result.unicodeScalars.append(allowed.contains(scalar) ? scalar : "_")
        }
        while result.contains("__") { result = result.replacingOccurrences(of: "__", with: "_") }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return String((result.isEmpty ? "LabelWerk" : result).prefix(127))
    }

    /// Ist `id` eine gültige Kennung (`[A-Za-z0-9._-]{1,64}`)?
    public static func isValidManagedID(_ id: String) -> Bool {
        guard (1...64).contains(id.unicodeScalars.count) else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }
    }
}
