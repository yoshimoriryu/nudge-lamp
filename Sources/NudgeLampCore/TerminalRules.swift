import Foundation

/// How to jump to a session in a terminal Nudge Lamp has no AppleScript for. A rule matches when
/// the session's environment has `env` set, and runs `reveal` with that environment.
///
/// Users add rules in ~/.config/nudge-lamp/terminals.json, a JSON array of these objects.
/// Their rules are tried before the built-in ones.
public struct TerminalRule: Codable, Equatable, Sendable {
    public var name: String
    /// A variable the terminal sets in every pane, such as REX_BLOCK or WEZTERM_PANE.
    public var env: String
    /// The command, run directly with no shell. "{env:NAME}" becomes the session's NAME and
    /// "{tty}" its terminal device. A bare program name is looked up in `TerminalRules.searchPath`.
    public var reveal: [String]
    /// Bundle ID of the app to bring to the front afterwards.
    public var app: String?
    /// Optional command, filled in like `reveal`, that exits 0 when the session's pane is the one
    /// in front. Asked only while `app` is the frontmost app, so a session you are watching is
    /// marked seen.
    public var focus: [String]?

    public init(name: String, env: String, reveal: [String], app: String? = nil, focus: [String]? = nil) {
        self.name = name
        self.env = env
        self.reveal = reveal
        self.app = app
        self.focus = focus
    }
}

public enum TerminalRules {
    public static let builtIn = [
        // Rex runs shells under a background server, so the parent-process walk never finds Rex.app.
        TerminalRule(
            name: "Rex", env: "REX_BLOCK", reveal: ["rex", "do", "-e", rexReveal], app: "com.superlogical.rex",
            focus: ["rex", "do", "-e", rexFocus]
        ),
    ]

    /// Succeeds when the pane is focused in its Rex session's active tab. Rex does not say which
    /// session the app shows, so a pane in a session that is not on screen can pass too.
    static let rexFocus = """
        local v = rex.call("session.view", {session_id = rex.session_id})
        for _, w in ipairs(v.windows) do
          if w.window_id == v.active_window_id and w.focused_block_id == rex.block_id then return end
        end
        error("not focused")
        """

    /// Focuses the pane, which makes its tab the session's active one, then asks each Rex Mac app
    /// to show that session and tab. The app keeps its own idea of which tab is showing, so the tab
    /// is passed explicitly. That second step needs Remote Control on in Rex's settings; without it
    /// the app refuses and the pane is still focused.
    static let rexReveal = """
        rex.call("session.focus_block", {session_id = rex.session_id, block_id = rex.block_id})
        pcall(function()
          local tab = rex.call("session.view", {session_id = rex.session_id}).active_window_id
          for _, c in ipairs(rex.call("client.list").clients) do
            if c.info and c.info.kind == "app" and c.info.platform == "macos" and c.connection_state == "connected" then
              pcall(rex.call, "client.perform", {client_id = c.client_id, action = "session.select", args = {session_id = rex.session_id, window_id = tab}})
            end
          end
        end)
        """

    public static let userFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/nudge-lamp/terminals.json")

    /// The user's rules followed by the built-in ones. A missing file adds none; a broken one throws.
    public static func load(from url: URL = userFile) throws -> [TerminalRule] {
        guard FileManager.default.fileExists(atPath: url.path) else { return builtIn }
        return try JSONDecoder().decode([TerminalRule].self, from: Data(contentsOf: url)) + builtIn
    }

    /// The first rule whose variable the session has. `owningApp` is the app found by walking
    /// parent processes, if any: a different app than the rule's means the variable was inherited,
    /// for example by VS Code launched from a Rex shell, so the rule is skipped.
    public static func match(_ rules: [TerminalRule], env: [String: String], owningApp: String? = nil) -> TerminalRule? {
        rules.first { rule in
            !(env[rule.env] ?? "").isEmpty && (rule.app == nil || owningApp == nil || rule.app == owningApp)
        }
    }

    /// A rule's `reveal` or `focus` with placeholders filled in and the program resolved to a full
    /// path, or nil when a placeholder has no value or the program can't be found.
    public static func command(_ templates: [String], env: [String: String], tty: String?) -> [String]? {
        var argv: [String] = []
        for template in templates {
            guard let arg = expand(template, env: env, tty: tty) else { return nil }
            argv.append(arg)
        }
        guard let program = argv.first.flatMap({ executable($0) }) else { return nil }
        argv[0] = program
        return argv
    }

    static func expand(_ template: String, env: [String: String], tty: String?) -> String? {
        var result = ""
        var rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            guard let close = rest[open...].firstIndex(of: "}") else { break }
            let key = rest[rest.index(after: open)..<close]
            let value: String?
            if key == "tty" {
                value = tty
            } else if key.hasPrefix("env:") {
                value = env[String(key.dropFirst(4))]
            } else {
                value = String(rest[open...close])  // Not a placeholder; keep it as written.
            }
            guard let value else { return nil }
            result += rest[..<open] + value
            rest = rest[rest.index(after: close)...]
        }
        return result + rest
    }

    /// Where bare program names are looked up. Not the session's PATH: that can start with a
    /// project's own folders, such as node_modules/.bin, which a click must not run.
    static let searchPath = [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
        FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS",
    ]

    static func executable(_ program: String) -> String? {
        let candidates = program.contains("/") ? [program] : searchPath.map { "\($0)/\(program)" }
        return candidates.first { path in
            var isDirectory: ObjCBool = false
            return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
        }
    }
}
