import Foundation

/// The phone features without any UI: keeps the presence file in step and sends ntfy pushes.
/// The app feeds it presence readings and session views; it hands requests to `sender`.
/// Use it from one thread (the app uses the main thread), including the sender's completions.
public final class PhoneEngine {
    public struct Options: Equatable, Sendable {
        public var presenceOn: Bool
        public var pushOn: Bool
        public var awayAfter: TimeInterval
        public var grace: TimeInterval
        public var includeNames: Bool
        public var includeFinished: Bool
        public var scope: PushScope

        public init(
            presenceOn: Bool = true,
            pushOn: Bool = false,
            awayAfter: TimeInterval = 120,
            grace: TimeInterval = 30,
            includeNames: Bool = false,
            includeFinished: Bool = false,
            scope: PushScope = .everyWait
        ) {
            self.presenceOn = presenceOn
            self.pushOn = pushOn
            self.awayAfter = awayAfter
            self.grace = grace
            self.includeNames = includeNames
            self.includeFinished = includeFinished
            self.scope = scope
        }
    }

    /// Sends one request and calls back exactly once with the outcome, on the engine's thread.
    public typealias Sender = (URLRequest, @escaping (Result<Void, Ntfy.SendError>) -> Void) -> Void

    /// Requests time out after 15 s, so a dead server can hold at most this many open.
    public static let maxInFlight = 3

    public var options: Options {
        didSet { optionsChanged(from: oldValue) }
    }
    public private(set) var present = false
    public private(set) var status: String?
    public private(set) var config: ValidNtfyConfig?
    public private(set) var inFlight = 0
    public var markerURL: URL { marker.url }
    public var markerError: SecureFileError? { marker.lastError }
    /// The presence file exists, so Claude Code is skipping its own pushes.
    public var muting: Bool { marker.onDisk == true }

    private var marker: PresenceMarker
    private var policy: PushPolicy
    private let sender: Sender
    private let clock: () -> Date

    public init(
        markerURL: URL,
        options: Options = Options(),
        sender: @escaping Sender,
        clock: @escaping () -> Date = Date.init
    ) {
        self.marker = PresenceMarker(url: markerURL)
        self.options = options
        self.sender = sender
        self.clock = clock
        self.policy = PushPolicy()
        optionsChanged(from: nil)
    }

    // MARK: Lifecycle

    /// Clears a file left by an earlier run before anything else.
    public func start() { marker.clear() }

    /// Removes the presence file. For quit.
    public func shutdown() { marker.clear() }

    /// New ntfy settings, or nil when the file is missing or broken. Episodes went unwatched
    /// while there were no settings, so they start over instead of firing at once.
    public func setConfig(_ new: ValidNtfyConfig?) {
        let came = config == nil && new != nil
        config = new
        if came { policy.reset() }
    }

    // MARK: Tick

    /// Updates the presence file. Run it first on every tick, and right away on lock or sleep.
    public func applyPresence(_ input: PresenceInput, now: Date) {
        present = Presence.isPresent(input, awayAfter: options.awayAfter)
        marker.apply(present: options.presenceOn && present, now: now)
    }

    /// Sends a push if one is due. Run it after `applyPresence`, once the session views are fresh.
    public func pushIfDue(_ views: [SessionView], now: Date) {
        guard options.pushOn, let config else { return }
        guard let batch = policy.update(views, away: !present, muted: muting, now: now) else { return }
        let content = PushContent.make(for: batch.items, includeNames: options.includeNames)
        send(content, to: config, label: "Pushed") { [weak self] ok in
            guard let self else { return }
            if ok {
                self.policy.delivered(batch, now: self.clock())
            } else {
                self.policy.failed(batch, now: self.clock())
            }
        }
    }

    /// A sample push, sent whatever the presence. Does nothing without settings.
    public func sendTest() {
        guard let config else { return }
        let content = PushContent(
            title: "Test from Nudge Lamp",
            body: "Phone pushes work. Real ones come when a session waits and you are away from the Mac.",
            priority: 3,
            tags: ["bulb"]
        )
        status = "Sending test push…"
        send(content, to: config, label: "Test push sent") { _ in }
    }

    private func send(_ content: PushContent, to config: ValidNtfyConfig, label: String, done: @escaping (Bool) -> Void) {
        guard inFlight < Self.maxInFlight else {
            status = "Holding pushes: earlier ones are still sending"
            done(false)
            return
        }
        inFlight += 1
        sender(Ntfy.request(config, content: content)) { [weak self] result in
            guard let self else { return }
            self.inFlight -= 1
            let time = self.clock().formatted(date: .omitted, time: .shortened)
            switch result {
            case .success:
                self.status = "\(label) at \(time)"
                done(true)
            case .failure(let error):
                self.status = "Failed at \(time): \(error.description). Will retry"
                done(false)
            }
        }
    }

    private func optionsChanged(from old: Options?) {
        policy.settings.grace = options.grace
        policy.settings.includeFinished = options.includeFinished
        policy.settings.scope = options.scope
        if let old, !old.pushOn && options.pushOn {
            // Sessions already waiting count from now, so switching on never sends an instant burst.
            policy.reset()
            status = nil
        }
        if old?.presenceOn == true && !options.presenceOn {
            marker.apply(present: false, now: clock())
        }
    }
}
