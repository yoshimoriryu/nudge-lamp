import Foundation

/// Decides when to keep the Mac from idle sleep. A sleeping Mac runs nothing: Claude Code stops,
/// and neither the Claude app's push nor an ntfy push can go out. So while a session works or
/// waits for you, Nudge Lamp holds a "prevent idle system sleep" power assertion, as `caffeinate`
/// does. The display may still sleep, and a closed lid still sleeps the Mac.
///
/// Waiting is capped, so a prompt left for hours does not keep the Mac up all night.
public struct WakePolicy: Sendable {
    /// How long a waiting session keeps the Mac awake: time to push and for you to answer from the phone.
    public var blockedFor: TimeInterval
    /// How long a finished, unseen session keeps it awake: enough for a "finished" push to go out.
    public var finishedFor: TimeInterval

    private var since: [String: (state: LampState, at: Date)] = [:]

    public init(blockedFor: TimeInterval = 1800, finishedFor: TimeInterval = 300) {
        self.blockedFor = blockedFor
        self.finishedFor = finishedFor
    }

    public mutating func shouldStayAwake(_ views: [SessionView], now: Date) -> Bool {
        var live = Set<String>()
        var awake = false
        for view in views {
            let id = view.record.sessionId
            live.insert(id)
            let limit: TimeInterval
            switch view.state {
            case .working:
                since[id] = nil
                awake = true
                continue
            case .blocked: limit = blockedFor
            case .finished: limit = finishedFor
            case .idle:
                since[id] = nil
                continue
            }
            var entry = since[id]
            if entry?.state != view.state || entry.map({ $0.at > now }) == true {
                entry = (view.state, now)
                since[id] = entry
            }
            if let entry, now.timeIntervalSince(entry.at) < limit { awake = true }
        }
        if since.keys.contains(where: { !live.contains($0) }) {
            since = since.filter { live.contains($0.key) }
        }
        return awake
    }
}
