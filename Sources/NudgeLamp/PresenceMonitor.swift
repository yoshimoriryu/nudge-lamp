import NudgeLampCore
import AppKit

/// Watches the signals that say whether someone is at the Mac: screen lock, display and system
/// sleep, fast user switching, and keyboard or mouse idle time.
@MainActor
final class PresenceMonitor {
    /// Called right away when the lock or sleep state changes, so the presence file can go
    /// before the Mac sleeps instead of on the next timer tick.
    var onChange: () -> Void = {}

    private(set) var screenLocked: Bool
    private var systemAsleep = false
    private var displaysAsleep = false
    private var sessionInactive = false
    private var lockCheckedAt = Date()
    private var wokeAt: Date?

    /// Lock notifications can be missed, for example across a crash of loginwindow. The lock
    /// state is re-read this often as a safety net. Reading it is one call to the window server.
    private static let lockRecheck: TimeInterval = 15
    private static let anyInput = CGEventType(rawValue: ~0)!

    var asleep: Bool { systemAsleep || displaysAsleep || sessionInactive }

    init() {
        screenLocked = Self.readLockState() ?? false
        let workspace = NSWorkspace.shared.notificationCenter
        let watched: [(Notification.Name, Flag, Bool)] = [
            (NSWorkspace.willSleepNotification, .system, true),
            (NSWorkspace.didWakeNotification, .system, false),
            (NSWorkspace.screensDidSleepNotification, .displays, true),
            (NSWorkspace.screensDidWakeNotification, .displays, false),
            (NSWorkspace.sessionDidResignActiveNotification, .session, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .session, false),
        ]
        for (name, flag, value) in watched {
            // willSleep has a short deadline, so this runs synchronously on the posting (main) thread.
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.set(flag, value) }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.lockCheckedAt = Date()
                    self.set(.locked, locked)
                }
            }
        }
    }

    /// The current reading, for `Presence.isPresent`.
    func input(now: Date = Date()) -> PresenceInput {
        if !(0..<Self.lockRecheck).contains(now.timeIntervalSince(lockCheckedAt)) {
            lockCheckedAt = now
            if let locked = Self.readLockState() { screenLocked = locked }
        }
        // hidSystemState counts only real keyboard, mouse and trackpad events. Events that other
        // apps post (mouse jigglers, remote control, UI automation) do not make you present.
        return PresenceInput(
            screenLocked: screenLocked,
            asleep: asleep,
            secondsSinceInput: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: Self.anyInput),
            secondsSinceWake: wokeAt.map { now.timeIntervalSince($0) }
        )
    }

    private enum Flag: Sendable {
        case system, displays, session, locked
    }

    private func set(_ flag: Flag, _ value: Bool) {
        if flag == .system && !value { wokeAt = Date() }
        let old: Bool
        switch flag {
        case .system: old = systemAsleep; systemAsleep = value
        case .displays: old = displaysAsleep; displaysAsleep = value
        case .session: old = sessionInactive; sessionInactive = value
        case .locked: old = screenLocked; screenLocked = value
        }
        if old != value { onChange() }
    }

    /// The window server's own lock flag. Nil when it cannot be read.
    private static func readLockState() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
