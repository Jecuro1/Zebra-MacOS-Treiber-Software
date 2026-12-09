import Foundation

/// Abrufabstand eines Druckers: normal `base` (15 s), 2 Minuten lang 5 s nach einem Auftrag,
/// nach Fehlern exponentiell länger bis 5 Minuten.
public struct PollSchedule: Sendable, Equatable {
    public var base: Double
    public private(set) var failures: Int = 0
    public private(set) var fastUntil: Date?

    public static let fastInterval: Double = 5
    public static let fastDuration: TimeInterval = 120
    public static let maximumBackoff: Double = 300

    public init(base: Double) {
        self.base = base
    }

    /// Wartezeit bis zum nächsten Abruf.
    public func nextDelay(now: Date) -> Double {
        if failures > 0 {
            let factor = pow(2.0, Double(min(failures, 10)))
            return min(base * factor, PollSchedule.maximumBackoff)
        }
        if let fastUntil, now < fastUntil {
            return min(PollSchedule.fastInterval, base)
        }
        return base
    }

    public mutating func recordSuccess(activity: Bool, now: Date) {
        failures = 0
        if activity { fastUntil = now.addingTimeInterval(PollSchedule.fastDuration) }
    }

    public mutating func recordFailure() {
        failures += 1
    }
}
