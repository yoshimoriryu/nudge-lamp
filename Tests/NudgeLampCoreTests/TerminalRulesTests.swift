import Foundation
import Testing
@testable import NudgeLampCore

@Suite struct TerminalRulesTests {
    let rex = TerminalRules.builtIn[0]

    @Test func rexMatchesOnItsBlockVariable() {
        #expect(TerminalRules.match(TerminalRules.builtIn, env: ["REX_BLOCK": "block:1"]) == rex)
        #expect(TerminalRules.match(TerminalRules.builtIn, env: ["REX_BLOCK": ""]) == nil)
        #expect(TerminalRules.match(TerminalRules.builtIn, env: ["TERM_PROGRAM": "ghostty"]) == nil)
    }

    @Test func variableInheritedByAnotherAppIsIgnored() {
        let env = ["REX_BLOCK": "block:1"]
        #expect(TerminalRules.match(TerminalRules.builtIn, env: env, owningApp: "com.microsoft.VSCode") == nil)
        #expect(TerminalRules.match(TerminalRules.builtIn, env: env, owningApp: "com.superlogical.rex") == rex)
    }

    @Test func firstMatchingRuleWins() {
        let mine = TerminalRule(name: "Mine", env: "REX_BLOCK", reveal: ["/bin/echo"])
        #expect(TerminalRules.match([mine] + TerminalRules.builtIn, env: ["REX_BLOCK": "b"]) == mine)
    }

    @Test func commandFillsPlaceholdersAndFindsProgram() {
        let rule = TerminalRule(name: "T", env: "P", reveal: ["sh", "{env:P}", "{tty}", "x{env:P}y", "{literal}"])
        let argv = TerminalRules.command(rule.reveal, env: ["P": "a b\"; rm -rf ~"], tty: "/dev/ttys001")
        #expect(argv == ["/bin/sh", "a b\"; rm -rf ~", "/dev/ttys001", "xa b\"; rm -rf ~y", "{literal}"])
    }

    @Test func sessionPathIsNotSearched() throws {
        let scratch = try Scratch()
        let fake = scratch.file("rex")
        try Data("#!/bin/sh\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let rule = TerminalRule(name: "T", env: "P", reveal: ["rex"])
        #expect(TerminalRules.command(rule.reveal, env: ["PATH": scratch.url.path], tty: nil)?.first != fake.path)
    }

    @Test func missingValueOrProgramGivesNil() {
        let rule = TerminalRule(name: "T", env: "P", reveal: ["/bin/sh", "{env:MISSING}"])
        #expect(TerminalRules.command(rule.reveal, env: [:], tty: nil) == nil)
        for reveal in [["{tty}"], ["no-such-program-nudge"], ["bin/sh"], ["/usr/bin"], []] {
            #expect(TerminalRules.command(reveal, env: [:], tty: nil) == nil)
        }
    }

    @Test func userFileRulesComeFirst() throws {
        let scratch = try Scratch()
        let url = scratch.file("terminals.json")
        try Data(#"[{"name": "WezTerm", "env": "WEZTERM_PANE", "reveal": ["wezterm", "cli", "activate-pane", "--pane-id", "{env:WEZTERM_PANE}"]}]"#.utf8).write(to: url)
        let rules = try TerminalRules.load(from: url)
        #expect(rules.map(\.name) == ["WezTerm", "Rex"])
        #expect(rules[0].app == nil)
        #expect(rules[0].focus == nil)
    }

    @Test func focusCommandIsReadFromUserFile() throws {
        let scratch = try Scratch()
        let url = scratch.file("terminals.json")
        try Data(#"[{"name": "T", "env": "P", "reveal": ["/bin/echo"], "app": "a.b", "focus": ["/usr/bin/true", "{env:P}"]}]"#.utf8).write(to: url)
        let rule = try TerminalRules.load(from: url)[0]
        #expect(rule.focus.flatMap { TerminalRules.command($0, env: ["P": "1"], tty: nil) } == ["/usr/bin/true", "1"])
        #expect(rex.focus?.first == "rex")
    }

    @Test func missingFileGivesBuiltInsAndBrokenFileThrows() throws {
        let scratch = try Scratch()
        #expect(try TerminalRules.load(from: scratch.file("absent.json")) == TerminalRules.builtIn)
        let broken = scratch.file("broken.json")
        try Data("{".utf8).write(to: broken)
        #expect(throws: (any Error).self) { try TerminalRules.load(from: broken) }
    }
}
