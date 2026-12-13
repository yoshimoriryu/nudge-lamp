import Foundation

/// A simple pomodoro timer: 25 minutes of focus or a 5 minute break, one at a time.
/// It keeps an end date rather than counting ticks, so sleep, a busy main thread or a skipped
/// poll cannot stretch it. When one phase ends the timer stops; the user starts the next.
public struct Pomodoro: Sendable, Equatable {
    public enum Phase: String, Sendable, CaseIterable {
        case focus, rest

        public var length: TimeInterval {
            switch self {
            case .focus: 25 * 60
            case .rest: 5 * 60
            }
        }

        public var title: String {
            switch self {
            case .focus: "Focus"
            case .rest: "Break"
            }
        }
    }

    public private(set) var phase: Phase?
    public private(set) var endsAt: Date?

    public init() {}

    public var isRunning: Bool { phase != nil }

    public mutating func start(_ phase: Phase, now: Date) {
        self.phase = phase
        endsAt = now.addingTimeInterval(phase.length)
    }

    public mutating func stop() {
        phase = nil
        endsAt = nil
    }

    /// Seconds left, or nil when stopped. Never negative.
    public func remaining(now: Date) -> TimeInterval? {
        guard let endsAt else { return nil }
        return max(0, endsAt.timeIntervalSince(now))
    }

    /// Stops the timer and returns its phase once that phase's time is up. Nil otherwise.
    public mutating func tick(now: Date) -> Phase? {
        guard let phase, let endsAt, now >= endsAt else { return nil }
        stop()
        return phase
    }

    /// Whole minutes left, rounded up, for the menu bar: "25m" down to "1m".
    /// It changes once a minute, so the menu bar is not redrawn every second.
    public static func shortLabel(_ remaining: TimeInterval) -> String {
        "\(max(1, (seconds(remaining) + 59) / 60))m"
    }

    /// Minutes and seconds left for the menu: "24:59".
    public static func clockLabel(_ remaining: TimeInterval) -> String {
        let seconds = seconds(remaining)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Rounded to the nearest second first, since Date arithmetic can leave 1500 as 1500.0000001,
    /// which would otherwise round up to an extra minute.
    private static func seconds(_ remaining: TimeInterval) -> Int {
        max(0, Int(remaining.rounded()))
    }
}
