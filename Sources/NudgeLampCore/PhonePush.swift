import Foundation

/// One session in a phone push.
public struct PushItem: Equatable, Sendable {
    public let sessionId: String
    public let state: LampState
    public let name: String
    public let waitingFor: String?

    public init(sessionId: String, state: LampState, name: String, waitingFor: String? = nil) {
        self.sessionId = sessionId
        self.state = state
        self.name = name
        self.waitingFor = waitingFor
    }
}

/// Decides when to push to the phone. Pure logic: the caller sends what it returns.
///
/// A session that starts needing you opens an episode. The episode is pushed once, when all of
/// these hold:
/// - it has lasted `grace` seconds, so a prompt answered at the Mac never reaches the phone,
/// - the user is away from the Mac right now,
/// - the same session was not pushed within `sessionCooldown`, so a run of permission prompts
///   one after another sends one push, not ten,
/// - the rate limiter has a token. Everything due at once goes out as a single push.
///
/// A due episode that hits the cooldown or the rate limit stays pending and goes out later,
/// so nothing that still needs you is silently dropped.
///
/// `update` hands out a batch and marks it as sending. The caller reports the outcome with
/// `delivered` or `failed`. A failed batch is retried after a backoff that doubles from
/// `retryAfter` up to `maxRetryAfter`, so a dead server is not hammered and a Wi-Fi blip
/// after wake does not lose the push.
/// Which waits ntfy pushes for.
public enum PushScope: String, Equatable, Sendable, CaseIterable {
    /// Every wait while you are away.
    case everyWait
    /// Only waits that began while the presence file was muting the Claude app. Claude Code
    /// checks that file once, when it would push, so these are exactly the waits whose Claude
    /// push was skipped. Covers the gap without doubling the pushes the Claude app does send.
    case onlyMuted
}

public struct PushPolicy: Sendable {
    public struct Settings: Equatable, Sendable {
        public var scope: PushScope = .everyWait
        public var grace: TimeInterval
        public var includeFinished: Bool
        public var sessionCooldown: TimeInterval
        /// Pushes allowed back to back.
        public var burst: Int
        /// One more push is allowed after each of these intervals, up to `burst`.
        public var refillEvery: TimeInterval
        public var retryAfter: TimeInterval
        public var maxRetryAfter: TimeInterval

        public init(
            grace: TimeInterval = 30,
            includeFinished: Bool = false,
            sessionCooldown: TimeInterval = 120,
            burst: Int = 5,
            refillEvery: TimeInterval = 120,
            retryAfter: TimeInterval = 30,
            maxRetryAfter: TimeInterval = 600
        ) {
            self.grace = grace
            self.includeFinished = includeFinished
            self.sessionCooldown = sessionCooldown
            self.burst = burst
            self.refillEvery = refillEvery
            self.retryAfter = retryAfter
            self.maxRetryAfter = maxRetryAfter
        }
    }

    public var settings: Settings

    private struct Episode: Sendable {
        var serial: Int
        var state: LampState
        var since: Date
        var pushed: Bool
        var sending: Bool
        /// The presence file existed when the wait began, so the Claude app did not push it.
        var muted: Bool
    }

    private var episodes: [String: Episode] = [:]
    private var nextSerial = 0
    private var retryAt: Date?
    private var failures = 0
    private var lastPushed: [String: Date] = [:]
    private var tokens: Double
    private var refilledAt: Date?

    public init(settings: Settings = Settings()) {
        self.settings = settings
        self.tokens = Double(max(0, settings.burst))
    }

    /// Sessions with an open episode that has not been delivered yet.
    public var pendingCount: Int { episodes.values.filter { !$0.pushed }.count }

    /// Call once per tick with the current views. Returns a batch to send now, or nil.
    /// Every batch must be answered with `delivered` or `failed`.
    /// - Parameter muted: whether the presence file exists right now, muting the Claude app.
    public mutating func update(_ views: [SessionView], away: Bool, muted: Bool = false, now: Date) -> PushBatch? {
        refill(now: now)
        if let retry = retryAt, retry > now.addingTimeInterval(settings.maxRetryAfter) {
            // The clock went back past the retry time. Do not wait out the difference.
            retryAt = now
        }

        var live = Set<String>()
        live.reserveCapacity(views.count)
        var due: [PushItem] = []

        for view in views {
            let id = view.record.sessionId
            live.insert(id)
            guard wanted(view.state) else {
                episodes[id] = nil
                continue
            }
            var episode = episodes[id]
            if episode?.state != view.state {
                nextSerial += 1
                episode = Episode(serial: nextSerial, state: view.state, since: now, pushed: false, sending: false, muted: muted)
            }
            guard var open = episode else { continue }
            // A clock set backwards would otherwise hold the episode until it caught up.
            if open.since > now { open.since = now }
            episodes[id] = open

            guard away, !open.pushed, !open.sending, now.timeIntervalSince(open.since) >= settings.grace else { continue }
            if settings.scope == .onlyMuted && !open.muted { continue }
            if var last = lastPushed[id] {
                // After the clock goes back, the cooldown restarts from now instead of being skipped.
                if last > now {
                    last = now
                    lastPushed[id] = now
                }
                if now.timeIntervalSince(last) < settings.sessionCooldown { continue }
            }
            due.append(PushItem(
                sessionId: id,
                state: view.state,
                name: view.record.displayName,
                waitingFor: view.state == .blocked ? view.record.waitingFor : nil
            ))
        }

        // Forget sessions that ended. Checking first avoids rebuilding the dictionaries every tick.
        if episodes.keys.contains(where: { !live.contains($0) }) {
            episodes = episodes.filter { live.contains($0.key) }
        }
        if lastPushed.keys.contains(where: { !live.contains($0) }) {
            lastPushed = lastPushed.filter { live.contains($0.key) }
        }

        guard !due.isEmpty, tokens >= 1 else { return nil }
        if let retry = retryAt, now < retry { return nil }
        // The token is spent on the attempt, so failures cannot turn into a tight retry loop.
        tokens -= 1
        var serials: [String: Int] = [:]
        for item in due {
            episodes[item.sessionId]?.sending = true
            serials[item.sessionId] = episodes[item.sessionId]?.serial
        }
        let items = due.sorted { a, b in
            if a.state != b.state { return a.state > b.state }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return PushBatch(items: items, serials: serials)
    }

    /// The batch reached the server. Its episodes are done.
    public mutating func delivered(_ batch: PushBatch, now: Date) {
        failures = 0
        retryAt = nil
        for (id, serial) in batch.serials {
            // The session may have moved on to a new episode while the request was out.
            guard var episode = episodes[id], episode.serial == serial else { continue }
            episode.pushed = true
            episode.sending = false
            episodes[id] = episode
            lastPushed[id] = now
        }
    }

    /// The batch did not go out. Its episodes stay pending and are retried after a backoff.
    public mutating func failed(_ batch: PushBatch, now: Date) {
        failures += 1
        let delay = min(settings.maxRetryAfter, settings.retryAfter * pow(2, Double(min(failures - 1, 20))))
        retryAt = now.addingTimeInterval(max(0, delay))
        for (id, serial) in batch.serials {
            guard episodes[id]?.serial == serial else { continue }
            episodes[id]?.sending = false
        }
    }

    /// When the next attempt is allowed after a failure, if one is waiting.
    public var nextRetry: Date? { retryAt }

    /// Forgets every episode, for example when phone pushes are switched on again.
    /// Sessions already waiting count from now, so switching on never fires an instant burst.
    public mutating func reset() {
        episodes.removeAll()
        lastPushed.removeAll()
        retryAt = nil
        failures = 0
    }

    private func wanted(_ state: LampState) -> Bool {
        state == .blocked || (settings.includeFinished && state == .finished)
    }

    private mutating func refill(now: Date) {
        let cap = Double(max(0, settings.burst))
        defer { refilledAt = now }
        guard let last = refilledAt, settings.refillEvery > 0 else { return }
        let elapsed = now.timeIntervalSince(last)
        guard elapsed > 0 else { return }
        tokens = min(cap, tokens + elapsed / settings.refillEvery)
    }
}

/// Sessions to push together, plus what the policy needs to match the outcome to them.
public struct PushBatch: Equatable, Sendable {
    public let items: [PushItem]
    let serials: [String: Int]
}

/// The text of a phone push.
public struct PushContent: Equatable, Sendable {
    public var title: String
    public var body: String
    /// ntfy priority, 1 (min) to 5 (max).
    public var priority: Int
    /// ntfy turns known tags into emoji. "bulb" shows a light bulb.
    public var tags: [String]

    public init(title: String, body: String, priority: Int, tags: [String]) {
        self.title = title
        self.body = body
        self.priority = priority
        self.tags = tags
    }

    public static let maxNameLength = 60
    public static let maxListed = 5

    /// Builds the push text. Without `includeNames` it says only how many sessions need you,
    /// since session names are written from your prompts and can say what you are working on.
    /// Folders and prompt text are never included.
    public static func make(for items: [PushItem], includeNames: Bool) -> PushContent {
        let blocked = items.filter { $0.state == .blocked }.count
        let finished = items.filter { $0.state == .finished }.count

        let title: String
        if blocked > 0 {
            title = blocked == 1
                ? "A Claude Code session is waiting for you"
                : "\(blocked) Claude Code sessions are waiting for you"
        } else {
            title = finished == 1
                ? "A Claude Code session finished"
                : "\(finished) Claude Code sessions finished"
        }

        var lines: [String] = []
        if includeNames {
            for item in items.prefix(maxListed) {
                let name = clean(item.name, limit: maxNameLength)
                switch item.state {
                case .blocked:
                    let reason = item.waitingFor.map { clean($0, limit: 40) }.flatMap { $0.isEmpty ? nil : $0 }
                    lines.append(reason.map { "\(name): waiting for \($0)" } ?? "\(name): waiting")
                default:
                    lines.append("\(name): finished")
                }
            }
            if items.count > maxListed { lines.append("and \(items.count - maxListed) more") }
        } else if blocked > 0 && finished > 0 {
            lines.append("\(blocked) waiting, \(finished) finished.")
        }
        lines.append("Answer on your Mac.")

        return PushContent(
            title: title,
            body: lines.joined(separator: "\n"),
            priority: blocked > 0 ? 4 : 3,
            tags: ["bulb"]
        )
    }

    /// Strips control and invisible formatting characters (which could fake line breaks or flip
    /// text direction), squeezes whitespace and shortens to `limit` characters.
    public static func clean(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .format where scalar == "\u{200D}" || scalar == "\u{200C}":
                // Joiners hold emoji like 👩‍💻 and some scripts together, and cannot fake lines or direction.
                scalars.append(scalar)
                lastWasSpace = false
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                continue
            case .spaceSeparator:
                if !lastWasSpace { scalars.append(" ") }
                lastWasSpace = true
            default:
                scalars.append(scalar)
                lastWasSpace = false
            }
        }
        var result = String(scalars)
        if result.hasSuffix(" ") { result.removeLast() }
        guard result.count > limit else { return result }
        return String(result.prefix(max(0, limit - 1))) + "…"
    }
}
