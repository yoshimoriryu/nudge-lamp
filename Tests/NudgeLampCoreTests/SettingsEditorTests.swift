import Darwin
import Foundation
import Testing
@testable import NudgeLampCore

private let path = "/Users/me/Library/Application Support/NudgeLamp/present"
private let setup = SettingsEditor.Change(
    env: [ClaudeSettings.presenceKey: path],
    flags: [SettingsEditor.pushWhenActionsRequired: true]
)

private func object(_ text: String) -> NSDictionary {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? NSDictionary ?? [:]
}

@Suite struct SettingsEditorTextTests {
    /// A settings file like a real one: nested objects, arrays, escapes and a key named "environment".
    private let realistic = """
    {
      "model": "opus",
      "statusLine": {
        "type": "command",
        "command": "echo \\"{not: json}\\" ,]"
      },
      "autoMode": {
        "environment": [
          "env: none, {braces} in strings",
          "quote \\" and backslash \\\\"
        ]
      },
      "theme": "dark"
    }

    """

    @Test func addsEnvAsOneNewBlockAndChangesNothingElse() throws {
        let result = try SettingsEditor.applying(.init(env: [ClaudeSettings.presenceKey: path]), to: realistic)
        let expected = realistic.replacingOccurrences(of: "{\n  \"model\"", with: """
        {
          "env": {
            "CLAUDE_CLIENT_PRESENCE_FILE": "\(path)"
          },
          "model"
        """)
        #expect(result == expected, "only lines were added:\n\(result)")
    }

    @Test func keepsKeyOrderAndByteForByteRestOfTheFile() throws {
        let result = try SettingsEditor.applying(setup, to: realistic)
        // Exactly the new lines after the opening brace, then the original file byte for byte.
        let inserted = """
        {
          "env": {
            "CLAUDE_CLIENT_PRESENCE_FILE": "\(path)"
          },
          "inputNeededNotifEnabled": true,
        """
        #expect(result == inserted + realistic.dropFirst(1))
        // The original keys keep their order; the new ones come first.
        let keys = try SettingsEditor.scan(result).members.map(\.key)
        #expect(keys == ["env", "inputNeededNotifEnabled", "model", "statusLine", "autoMode", "theme"])
    }

    @Test func addsInsideExistingEnvWithoutTouchingOtherVariables() throws {
        let text = """
        {
          "env": {
            "FOO": "bar"
          },
          "model": "opus"
        }
        """
        let result = try SettingsEditor.applying(.init(env: [ClaudeSettings.presenceKey: path]), to: text)
        #expect(result == """
        {
          "env": {
            "CLAUDE_CLIENT_PRESENCE_FILE": "\(path)",
            "FOO": "bar"
          },
          "model": "opus"
        }
        """)
    }

    @Test func replacesAnExistingValueInPlace() throws {
        let text = """
        {
          "env": { "CLAUDE_CLIENT_PRESENCE_FILE": "/old/path", "X": "1" }
        }
        """
        let result = try SettingsEditor.applying(.init(env: [ClaudeSettings.presenceKey: path]), to: text)
        #expect(result == text.replacingOccurrences(of: "\"/old/path\"", with: "\"\(path)\""))
    }

    @Test func turnsAnExistingFlagOnInPlace() throws {
        let text = "{\n  \"inputNeededNotifEnabled\": false,\n  \"model\": \"opus\"\n}\n"
        let result = try SettingsEditor.applying(.init(flags: [SettingsEditor.pushWhenActionsRequired: true]), to: text)
        #expect(result == "{\n  \"inputNeededNotifEnabled\": true,\n  \"model\": \"opus\"\n}\n")
    }

    @Test func applyingTwiceChangesNothingTheSecondTime() throws {
        let once = try SettingsEditor.applying(setup, to: realistic)
        let twice = try SettingsEditor.applying(setup, to: once)
        #expect(twice == once)
    }

    @Test func worksOnEmptyAndMinifiedFiles() throws {
        let empty = try SettingsEditor.applying(setup, to: "{}")
        #expect(object(empty) == ["env": [ClaudeSettings.presenceKey: path], "inputNeededNotifEnabled": true])

        let minified = #"{"model":"opus","env":{"A":"1"}}"#
        let result = try SettingsEditor.applying(setup, to: minified)
        #expect(object(result) == ["model": "opus", "env": ["A": "1", ClaudeSettings.presenceKey: path], "inputNeededNotifEnabled": true])
    }

    @Test func followsTheFilesIndentation() throws {
        let tabs = "{\n\t\"model\": \"opus\"\n}"
        let result = try SettingsEditor.applying(.init(env: ["K": "v"]), to: tabs)
        #expect(result == "{\n\t\"env\": {\n\t\t\"K\": \"v\"\n\t},\n\t\"model\": \"opus\"\n}")
    }

    @Test func valuesWithQuotesAndBackslashesAreEscaped() throws {
        let tricky = #"/tmp/we"ird\path"#
        let result = try SettingsEditor.applying(.init(env: ["K": tricky]), to: "{}")
        #expect((object(result)["env"] as? [String: String])?["K"] == tricky)
    }

    @Test(arguments: ["", "not json", "{", "[1,2]", "\"string\"", "{\"a\": }", "{\"a\": 1,}", "{\"a\" 1}"])
    func refusesAnythingThatIsNotAValidObject(text: String) {
        #expect(throws: SettingsEditor.Failure.self) { try SettingsEditor.applying(setup, to: text) }
    }

    @Test func refusesEnvThatIsNotAnObject() {
        #expect(throws: SettingsEditor.Failure.envIsNotAnObject) {
            try SettingsEditor.applying(.init(env: ["K": "v"]), to: #"{"env": "oops"}"#)
        }
    }

    @Test func duplicateKeysAreRefusedByTheVerifyStep() {
        // JSON with a duplicate key is ambiguous; the parse check must not let an edit land in the wrong copy.
        let text = #"{"env": {"A": "1"}, "env": {"B": "2"}}"#
        do {
            let result = try SettingsEditor.applying(.init(env: ["K": "v"]), to: text)
            // If it did edit, the visible (last) env must hold the new key.
            #expect((object(result)["env"] as? [String: String])?["K"] == "v")
        } catch {
            #expect(error == .verifyFailed)
        }
    }

    @Test func verifyRejectsAnyDifference() throws {
        let expected: [String: Any] = ["env": ["K": "v"], "model": "opus"]
        try SettingsEditor.verify(#"{"model":"opus","env":{"K":"v"}}"#, equals: expected)
        for wrong in [#"{"model":"opus"}"#, #"{"model":"opus","env":{"K":"x"}}"#,
                      #"{"model":"opus","env":{"K":"v"},"extra":1}"#, #"{"model":"sonnet","env":{"K":"v"}}"#] {
            #expect(throws: SettingsEditor.Failure.verifyFailed) { try SettingsEditor.verify(wrong, equals: expected) }
        }
        #expect(throws: SettingsEditor.Failure.invalidJSON) { try SettingsEditor.verify("{", equals: expected) }
    }

    // MARK: Removal

    @Test func removeUndoesApplyExactly() throws {
        let added = try SettingsEditor.applying(setup, to: realistic)
        let removed = try SettingsEditor.removing(
            envKeys: [ClaudeSettings.presenceKey], flags: [SettingsEditor.pushWhenActionsRequired], from: added
        )
        #expect(removed == realistic)
    }

    @Test func removeKeepsOtherEnvVariables() throws {
        let text = """
        {
          "env": {
            "CLAUDE_CLIENT_PRESENCE_FILE": "\(path)",
            "FOO": "bar"
          }
        }
        """
        let result = try SettingsEditor.removing(envKeys: [ClaudeSettings.presenceKey], flags: [], from: text)
        #expect(result == """
        {
          "env": {
            "FOO": "bar"
          }
        }
        """)
    }

    @Test func removingTheLastMemberTakesThePrecedingComma() throws {
        let text = "{\n  \"a\": 1,\n  \"inputNeededNotifEnabled\": true\n}"
        let result = try SettingsEditor.removing(envKeys: [], flags: ["inputNeededNotifEnabled"], from: text)
        #expect(result == "{\n  \"a\": 1\n}")
    }

    @Test func removingWhatIsNotThereChangesNothing() throws {
        let result = try SettingsEditor.removing(envKeys: ["NOPE"], flags: ["nope"], from: realistic)
        #expect(result == realistic)
    }
}

@Suite struct SettingsEditorFileTests {
    @Test func editsTheFileKeepsModeAndWritesABackup() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        let original = "{\n  \"model\": \"opus\"\n}\n"
        try scratch.write(original, to: url, mode: 0o644)

        let backup = try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }

        #expect(scratch.mode(url) == 0o644, "the file keeps its permissions")
        #expect(object(try String(contentsOf: url, encoding: .utf8))["env"] != nil)
        let saved = try #require(backup)
        #expect(try String(contentsOf: saved, encoding: .utf8) == original)
        #expect(saved.lastPathComponent == "settings.json.nudgelamp-backup")
    }

    @Test func createsAMissingFileOwnerOnly() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        let backup = try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        #expect(backup == nil, "there was nothing to back up")
        #expect(scratch.mode(url) == 0o600, "env may later hold tokens, so a new file is owner-only")
        #expect(object(try String(contentsOf: url, encoding: .utf8))["env"] != nil)
    }

    @Test(arguments: [0o600, 0o640, 0o644] as [mode_t])
    func keepsWhateverModeTheFileHad(mode: mode_t) throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        try scratch.write("{}", to: url, mode: mode)
        try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        #expect(scratch.mode(url) == mode)
        #expect(scratch.mode(scratch.file("settings.json.nudgelamp-backup")) == mode, "the backup is no more readable than the original")
    }

    @Test func followsASymlinkAndKeepsIt() throws {
        let scratch = try Scratch()
        let real = scratch.file("dotfiles-settings.json")
        try scratch.write("{}", to: real, mode: 0o644)
        let link = scratch.file("settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        try SettingsEditor.edit(link) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }

        #expect(scratch.isSymlink(link), "the link survives")
        #expect(object(try String(contentsOf: real, encoding: .utf8))["env"] != nil, "the real file was edited")
    }

    @Test func createsAMissingFile() throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent(".claude/settings.json")
        let backup = try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        #expect(backup == nil)
        #expect(object(try String(contentsOf: url, encoding: .utf8))["inputNeededNotifEnabled"] as? Bool == true)
    }

    @Test func brokenFileIsLeftExactlyAsItWas() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        try scratch.write("{ broken", to: url, mode: 0o644)
        #expect(throws: SettingsEditor.Failure.invalidJSON) {
            try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ broken")
        #expect(!SecureFile.exists(scratch.file("settings.json.nudgelamp-backup")), "no backup for an edit that never happened")
    }

    @Test func noChangeMeansNoWriteAndNoBackup() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        let done = try SettingsEditor.applying(setup, to: "{}")
        try scratch.write(done, to: url, mode: 0o644)
        let backup = try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        #expect(backup == nil)
        #expect(!SecureFile.exists(scratch.file("settings.json.nudgelamp-backup")))
    }

    @Test func aConcurrentSaveIsNeverOverwritten() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        try scratch.write("{}", to: url, mode: 0o644)
        // Claude Code saves the file (say, from /config) while the edit is being prepared.
        #expect(throws: SettingsEditor.Failure.changedWhileEditing) {
            try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in
                try? Data(#"{"theme": "light"}"#.utf8).write(to: url)
                return try SettingsEditor.applying(setup, to: text)
            }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == #"{"theme": "light"}"#, "their save wins")
    }

    @Test func refusesAFifoWithoutBlocking() throws {
        let scratch = try Scratch()
        let url = scratch.file("settings.json")
        #expect(mkfifo(url.path, 0o600) == 0)
        #expect(throws: SettingsEditor.Failure.self) {
            try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in try SettingsEditor.applying(setup, to: text) }
        }
    }
}
