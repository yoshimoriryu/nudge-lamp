import Darwin
import Foundation
import Synchronization

/// What the Mac tells us about whether someone is sitting at it.
public struct PresenceInput: Equatable, Sendable {
    public var screenLocked: Bool
    /// The display or the whole Mac is asleep, or another user's session is in front.
    public var asleep: Bool
    /// Seconds since the last keyboard, mouse or trackpad event.
    public var secondsSinceInput: TimeInterval
    /// Seconds since the Mac last woke from sleep, if it has slept since launch.
    public var secondsSinceWake: TimeInterval?

    public init(screenLocked: Bool, asleep: Bool, secondsSinceInput: TimeInterval, secondsSinceWake: TimeInterval? = nil) {
        self.screenLocked = screenLocked
        self.asleep = asleep
        self.secondsSinceInput = secondsSinceInput
        self.secondsSinceWake = secondsSinceWake
    }
}

public enum Presence {
    /// The user counts as present when the screen is unlocked and awake and they touched the
    /// keyboard or mouse within `awayAfter` seconds. Any doubt counts as away, because away only
    /// means "a phone push is allowed", while a wrong "present" would swallow pushes.
    public static func isPresent(_ input: PresenceInput, awayAfter: TimeInterval) -> Bool {
        guard !input.screenLocked, !input.asleep else { return false }
        guard input.secondsSinceInput.isFinite, awayAfter > 0 else { return false }
        // The idle counter may not run during sleep, so a Mac that woke by itself (for a
        // network task, say) could look freshly used. Only input after the wake counts.
        if let wake = input.secondsSinceWake, input.secondsSinceInput >= max(0, wake) { return false }
        return max(0, input.secondsSinceInput) < awayAfter
    }
}

/// Keeps the marker file named by Claude Code's `CLAUDE_CLIENT_PRESENCE_FILE` in step with presence.
///
/// Claude Code skips Remote Control mobile pushes while that file exists and checks it once per
/// push, without polling. So the file must exist only while the user is really at the Mac, and
/// must be gone whenever Nudge Lamp stops watching. A stale file would mute the phone.
///
/// Disk is touched only when the wanted state changes, plus one `lstat` every `verifyEvery`
/// seconds to repair the file if something else created or deleted it.
public struct PresenceMarker: Sendable {
    public let url: URL
    /// Written into the file, so the launchd sweeper can tell whose file it is and watch that process.
    public let owner: pid_t
    public var verifyEvery: TimeInterval
    /// What this marker last made true on disk. Nil before the first write and after an error.
    public private(set) var onDisk: Bool?
    public private(set) var lastError: SecureFileError?
    private var verifiedAt: Date = .distantPast

    public init(url: URL, owner: pid_t = getpid(), verifyEvery: TimeInterval = 30) {
        self.url = url
        self.owner = owner
        self.verifyEvery = verifyEvery
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NudgeLamp", isDirectory: true)
            .appendingPathComponent("present")
    }

    /// Creates or removes the file so it exists exactly when `present` is true.
    /// - Returns: true when the file was created or removed by this call.
    @discardableResult
    public mutating func apply(present: Bool, now: Date) -> Bool {
        let due = onDisk != present || !(0..<verifyEvery).contains(now.timeIntervalSince(verifiedAt))
        guard due else { return false }
        verifiedAt = now
        let actual = SecureFile.exists(url)
        do {
            if present {
                try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
                if !actual || !SecureFile.isOwnedRegularFile(url) {
                    try SecureFile.replace(url, with: Data("\(owner)\n".utf8))
                }
            } else if actual {
                try SecureFile.remove(url)
            }
            onDisk = present
            lastError = nil
            return actual != present
        } catch let error as SecureFileError {
            onDisk = nil
            lastError = error
            return false
        } catch {
            onDisk = nil
            lastError = .system(url.path, errno: EIO)
            return false
        }
    }

    /// Removes the file. Call it on quit, sleep and logout. Safe from a signal handler's queue.
    public mutating func clear() {
        try? SecureFile.remove(url)
        onDisk = false
        verifiedAt = .distantPast
    }
}

/// Reads the user's Claude Code settings to see whether the presence file is wired up.
public enum ClaudeSettings {
    public static let presenceKey = "CLAUDE_CLIENT_PRESENCE_FILE"

    public static var userSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    public enum PresenceSetup: Equatable, Sendable {
        /// `env.CLAUDE_CLIENT_PRESENCE_FILE` names Nudge Lamp's marker.
        case ready
        /// The key is missing, so Claude Code ignores the marker.
        case missing
        /// The key names some other file, perhaps another tool's.
        case otherFile(String)
        case unreadable
    }

    /// Checks a settings.json body. Never changes it: the file also holds the user's permission
    /// rules, so Nudge Lamp only reads it and offers a line to paste.
    public static func presenceSetup(settings data: Data?, marker: URL) -> PresenceSetup {
        guard let data else { return .missing }
        guard let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any] else {
            return .unreadable
        }
        guard let env = root["env"] as? [String: Any], let value = env[presenceKey] else { return .missing }
        guard let path = value as? String, !path.isEmpty else { return .otherFile(String(describing: value)) }
        return samePath(path, marker) ? .ready : .otherFile(path)
    }

    /// Reads ~/.claude/settings.json, capped at 1 MB. A missing file means the key is missing.
    /// The file may be a link into a dotfiles repo, so links are followed, but only a regular
    /// file is read, never a FIFO or device that could block.
    ///
    /// Claude Code also reads managed settings and the shell environment. A key set only there
    /// shows as missing here, so the menu names the file it checked.
    public static func presenceSetup(marker: URL, settingsURL: URL = userSettingsURL) -> PresenceSetup {
        guard SecureFile.exists(settingsURL) else { return .missing }
        guard let data = try? SecureFile.readRegular(settingsURL, limit: 1 << 20) else { return .unreadable }
        return presenceSetup(settings: data, marker: marker)
    }

    /// The line to add under `"env"` in settings.json, JSON-escaped so any path pastes safely.
    public static func snippet(marker: URL) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encoded = (try? encoder.encode(marker.path)).map { String(decoding: $0, as: UTF8.self) }
        return "\"\(presenceKey)\": \(encoded ?? "\"\"")"
    }

    static func samePath(_ configured: String, _ marker: URL) -> Bool {
        let expanded = (configured as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path == marker.standardizedFileURL.path
    }
}

/// Removes the presence file when Nudge Lamp cannot: on a crash, a termination signal, or a
/// main thread that stopped ticking. A file left behind would mute the phone.
public final class PresenceGuard: Sendable {
    public let url: URL
    /// How long the main thread may go without a heartbeat before the file is removed.
    public let limit: TimeInterval
    private let lastBeat: Mutex<Date?>

    public init(url: URL, limit: TimeInterval = 10) {
        self.url = url
        self.limit = limit
        self.lastBeat = Mutex(nil)
    }

    /// Called by the main thread on every tick.
    public func beat(now: Date = Date()) {
        lastBeat.withLock { $0 = now }
    }

    /// Called from a background queue. Removes the file if the main thread has gone quiet.
    /// - Returns: true when it removed the file.
    @discardableResult
    public func check(now: Date = Date()) -> Bool {
        let stale = lastBeat.withLock { beat in
            guard let last = beat else { return false }
            return now.timeIntervalSince(last) > limit
        }
        guard stale, SecureFile.exists(url) else { return false }
        return (try? SecureFile.remove(url)) != nil
    }

    // MARK: Watching the app from outside

    /// Removes the file the moment process `pid` exits, however it exits. A force quit sends
    /// SIGKILL, which the app itself can never catch, so Nudge Lamp starts a small second copy
    /// of itself that runs this and waits. It uses kqueue, so it costs nothing while it waits.
    ///
    /// - Returns: the source, which must be kept alive. Nil when `pid` was already gone, in
    ///   which case the file has been removed and `onExit` has run.
    public func watchExit(
        of pid: pid_t,
        queue: DispatchQueue,
        onExit: @escaping @Sendable () -> Void = {}
    ) -> DispatchSourceProcess? {
        let url = url
        // The exit event and the already-gone check below can both fire. Act once.
        let done = Mutex(false)
        let finish: @Sendable () -> Void = {
            // Remove under the lock, so whichever path loses the race returns only after the
            // file is really gone.
            let first = done.withLock { finished -> Bool in
                guard !finished else { return false }
                finished = true
                // A file that names another, live Nudge Lamp (a second copy started meanwhile)
                // is that copy's business. Anything else goes.
                if case .watch(let owner) = PresenceSweep.decide(
                    exists: SecureFile.exists(url),
                    contents: try? SecureFile.readPrivate(url, limit: 64),
                    isNudgeLamp: PresenceSweep.isNudgeLamp
                ), owner != pid {
                    return true
                }
                try? SecureFile.remove(url)
                return true
            }
            if first { onExit() }
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler {
            source.cancel()
            finish()
        }
        source.resume()
        // The process may have died before the source was armed, in which case no event comes.
        if Self.isGone(pid) {
            source.cancel()
            finish()
            return nil
        }
        return source
    }

    /// True when `pid` no longer runs: it does not exist, or it exited and waits to be reaped.
    /// A zombie still answers kill(pid, 0) but will never send another exit event.
    public static func isGone(_ pid: pid_t) -> Bool {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return false }
        return size == 0 || info.kp_proc.p_stat == SZOMB
    }

    // MARK: Signals

    /// Installs handlers that delete the file and then let the signal do what it normally does.
    /// They are plain C handlers, so they run even when the main thread is hung or the Swift
    /// runtime has trapped. Only async-signal-safe calls are made: unlink, signal and raise.
    public func installSignalHandlers(_ signals: [Int32] = PresenceGuard.handledSignals) {
        // The handler cannot touch Swift objects, so it gets a C string that is never freed.
        markerPathForSignals = strdup(url.path)
        for number in signals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = presenceSignalHandler
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(number, &action, nil)
        }
    }

    /// Termination requests plus the signals a crash or Swift runtime trap raises.
    /// SIGKILL cannot be caught by any process, so a force quit can still leave the file.
    public static let handledSignals: [Int32] = [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE]
}

/// Read only by the signal handler. Written once, before any handler is installed.
nonisolated(unsafe) private var markerPathForSignals: UnsafeMutablePointer<CChar>?

private func presenceSignalHandler(_ number: Int32) {
    if let path = markerPathForSignals { unlink(path) }
    // Put the default action back by hand. SA_RESETHAND is not enough: macOS ignores it for
    // SIGILL and SIGTRAP, which a Swift runtime trap raises, and the handler would then run
    // forever as the trapping instruction repeats. With the default back, re-raising (or
    // returning to a faulting instruction) ends the process the usual way, crash report included.
    signal(number, SIG_DFL)
    raise(number)
}

// MARK: launchd sweeper

/// The third line of defence for the presence file, run by launchd as `NudgeLamp --presence-sweep`.
///
/// launchd keeps the sweeper running while the file exists (`KeepAlive` with `PathState`), and
/// restarts it if it is killed. launchd itself cannot be killed by the user, so even when the app
/// and its guard die together, or the Mac restarts after a crash, the file is cleared within
/// seconds. While the file is absent the sweeper does not run at all.
public enum PresenceSweep {
    public static let label = "io.github.yoshimoriryu.nudgelamp.presence-sweep"

    public enum Decision: Equatable, Sendable {
        /// No file: nothing to do. launchd starts the sweeper again when one appears.
        case nothing
        /// The file has no live Nudge Lamp behind it.
        case remove
        /// The owner is alive. Wait for it to exit.
        case watch(pid_t)
    }

    /// - Parameters:
    ///   - contents: the file's bytes, or nil when it exists but cannot be read safely.
    ///   - isNudgeLamp: whether `pid` is a live (not zombie) Nudge Lamp process.
    public static func decide(exists: Bool, contents: Data?, isNudgeLamp: (pid_t) -> Bool) -> Decision {
        guard exists else { return .nothing }
        guard
            let contents,
            let text = String(data: contents, encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            pid > 1,
            isNudgeLamp(pid)
        else { return .remove }
        return .watch(pid)
    }

    /// Whether `pid` is a live process named NudgeLamp. A reused PID belonging to another
    /// program does not count, so a stale file is never kept alive by a stranger.
    public static func isNudgeLamp(_ pid: pid_t) -> Bool {
        guard !PresenceGuard.isGone(pid) else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return name == "NudgeLamp"
    }

    /// The launchd job. Paths are absolute because launchd does not expand `~`.
    public static func plist(executable: URL, marker: URL) throws -> Data {
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable.path, "--presence-sweep"],
            "KeepAlive": ["PathState": [marker.path: true]],
            // launchd waits this long before starting the job again, so a failing sweeper cannot spin.
            "ThrottleInterval": 5,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
        return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
}
