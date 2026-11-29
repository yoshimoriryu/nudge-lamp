import AppKit
import NudgeLampCore

/// Terminals whose AppleScript dictionary exposes each tab's tty, so Nudge Lamp can tell which
/// session you are looking at and jump to the exact tab. The first call to each one triggers
/// the macOS Automation prompt for that app.
@MainActor
enum ScriptableTerminal: CaseIterable {
    case iTerm2, terminal, ghostty

    nonisolated var bundleID: String {
        switch self {
        case .iTerm2: "com.googlecode.iterm2"
        case .terminal: "com.apple.Terminal"
        case .ghostty: "com.mitchellh.ghostty"
        }
    }

    nonisolated var name: String {
        switch self {
        case .iTerm2: "iTerm2"
        case .terminal: "Terminal"
        case .ghostty: "Ghostty"
        }
    }

    init?(bundleID: String?) {
        guard let match = Self.allCases.first(where: { $0.bundleID == bundleID }) else { return nil }
        self = match
    }

    /// The scriptable terminal in front of the user, if any.
    static var frontmost: ScriptableTerminal? {
        ScriptableTerminal(bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    // Compiled once, because the focus check can run every second.
    private static let focusScripts: [ScriptableTerminal: NSAppleScript] = Dictionary(
        uniqueKeysWithValues: allCases.compactMap { terminal in
            NSAppleScript(source: terminal.focusSource).map { (terminal, $0) }
        }
    )

    /// A hung terminal would otherwise hold the main thread for AppleScript's default two minutes.
    private var focusSource: String {
        "with timeout of 2 seconds\n\(focusStatement)\nend timeout"
    }

    private var focusStatement: String {
        switch self {
        case .iTerm2:
            "tell application id \"\(bundleID)\" to get tty of current session of current window"
        case .terminal:
            "tell application id \"\(bundleID)\" to get tty of selected tab of front window"
        case .ghostty:
            "tell application id \"\(bundleID)\" to get tty of focused terminal of selected tab of front window"
        }
    }

    /// The tty of the tab the user is looking at in this terminal.
    func focusedTTY() -> String? {
        guard let script = Self.focusScripts[self] else { return nil }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        return error == nil ? result.stringValue : nil
    }

    /// Brings the window, tab and split pane that own `tty` to the front.
    /// `tty` is spliced into AppleScript source, so anything but a plain device path is refused
    /// instead of trusting devname(3) never to return a quote.
    @discardableResult
    func reveal(tty: String) -> Bool {
        guard ProcessLookup.isPlainTTYPath(tty) else { return false }
        let body: String
        switch self {
        case .iTerm2:
            body = """
                repeat with w in windows
                  repeat with t in tabs of w
                    repeat with s in sessions of t
                      if tty of s is "\(tty)" then
                        tell w to select
                        tell t to select
                        tell s to select
                        activate
                        return true
                      end if
                    end repeat
                  end repeat
                end repeat
                """
        case .terminal:
            body = """
                repeat with w in windows
                  repeat with t in tabs of w
                    if tty of t is "\(tty)" then
                      set selected tab of w to t
                      set index of w to 1
                      activate
                      return true
                    end if
                  end repeat
                end repeat
                """
        case .ghostty:
            body = """
                repeat with t in terminals
                  if tty of t is "\(tty)" then
                    focus t
                    activate
                    return true
                  end if
                end repeat
                """
        }
        let source = "tell application id \"\(bundleID)\"\n\(body)\nend tell\nreturn false"
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil && (result?.booleanValue ?? false)
    }
}

enum Terminals {
    /// The app a session runs in, found by walking up its parent processes until one is a
    /// regular app. Works for any terminal, including the VS Code terminal, Warp and kitty.
    /// Returns nil for sessions under a detached tmux or screen server.
    static func owningApp(of pid: Int32) -> NSRunningApplication? {
        var current = pid
        for _ in 0..<16 {
            guard let parent = ProcessLookup.parent(of: current), parent > 1 else { return nil }
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular {
                return app
            }
            current = parent
        }
        return nil
    }

    /// Jumps to a session: the exact pane through a terminal rule (Rex, or the user's own rules),
    /// the exact tab in iTerm2, Terminal or Ghostty, or the owning app anywhere else.
    /// Returns a short description of what happened, for `--reveal`.
    @MainActor
    @discardableResult
    static func reveal(pid: Int32) -> String {
        let app = owningApp(of: pid)
        let tty = ProcessLookup.tty(of: pid)
        if let env = ProcessEnvironment.read(pid: pid),
           let rule = TerminalRules.match(
               (try? TerminalRules.load()) ?? TerminalRules.builtIn, env: env, owningApp: app?.bundleIdentifier
           ) {
            // App first: Rex.app re-selects the tab it was showing when it becomes active, which
            // would undo a pane switch made before.
            let ruleApp = rule.app.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
            if let target = ruleApp ?? app {
                target.activate()
                let deadline = Date().addingTimeInterval(1)
                while !target.isActive, Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                }
            }
            let ran = TerminalRules.command(rule, env: env, tty: tty).map { run($0, env: env) } ?? false
            return ran ? "focused the session's pane in \(rule.name)" : "\(rule.name) reveal command failed"
        }
        if let tty,
           let terminal = ScriptableTerminal(bundleID: app?.bundleIdentifier),
           terminal.reveal(tty: tty) {
            return "focused the \(tty) tab in \(terminal.name)"
        }
        guard let app else { return "no terminal app found for pid \(pid)" }
        app.activate()
        return "brought \(app.localizedName ?? app.bundleIdentifier ?? "the app") to the front"
    }

    /// Runs a rule's command with the session's environment, so the terminal's CLI finds its
    /// server the same way it would inside that pane. Gives up after 2 seconds.
    private static func run(_ argv: [String], env: [String: String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        guard !process.isRunning else {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}
