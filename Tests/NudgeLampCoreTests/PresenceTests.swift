import Darwin
import Foundation
import Synchronization
import Testing
@testable import NudgeLampCore

@Suite struct PresencePolicyTests {
    private func input(locked: Bool = false, asleep: Bool = false, idle: TimeInterval) -> PresenceInput {
        PresenceInput(screenLocked: locked, asleep: asleep, secondsSinceInput: idle)
    }

    @Test func recentInputOnUnlockedAwakeMacIsPresent() {
        #expect(Presence.isPresent(input(idle: 0), awayAfter: 120))
        #expect(Presence.isPresent(input(idle: 119.9), awayAfter: 120))
    }

    @Test func idleAtOrPastThresholdIsAway() {
        #expect(!Presence.isPresent(input(idle: 120), awayAfter: 120))
        #expect(!Presence.isPresent(input(idle: 10_000), awayAfter: 120))
    }

    @Test func lockedOrAsleepIsAwayEvenWithFreshInput() {
        #expect(!Presence.isPresent(input(locked: true, idle: 0), awayAfter: 120))
        #expect(!Presence.isPresent(input(asleep: true, idle: 0), awayAfter: 120))
        #expect(!Presence.isPresent(input(locked: true, asleep: true, idle: 0), awayAfter: 120))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonsenseIdleTimeCountsAsAway(idle: Double) {
        #expect(!Presence.isPresent(input(idle: idle), awayAfter: 120))
    }

    @Test func negativeIdleTimeMeansInputJustHappened() {
        #expect(Presence.isPresent(input(idle: -3), awayAfter: 120))
    }

    @Test func noInputSinceWakeIsAway() {
        // Last input was 50 s ago, but the Mac woke 20 s ago: nobody has touched it since.
        let input = PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 50, secondsSinceWake: 20)
        #expect(!Presence.isPresent(input, awayAfter: 120))
    }

    @Test func inputAfterWakeIsPresent() {
        let input = PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 5, secondsSinceWake: 20)
        #expect(Presence.isPresent(input, awayAfter: 120))
    }

    @Test func idleCounterStuckAtZeroOverSleepIsNotTrusted() {
        // If the counter reset during sleep it can read 0 right at wake, equal to the wake age.
        let input = PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 0, secondsSinceWake: 0)
        #expect(!Presence.isPresent(input, awayAfter: 120))
    }

    @Test(arguments: [0.0, -1, .nan])
    func nonPositiveThresholdNeverClaimsPresence(awayAfter: Double) {
        #expect(!Presence.isPresent(input(idle: 0), awayAfter: awayAfter))
    }
}

@Suite struct PresenceMarkerTests {
    private func marker(_ scratch: Scratch, verifyEvery: TimeInterval = 30) -> PresenceMarker {
        PresenceMarker(url: scratch.url.appendingPathComponent("NudgeLamp/present"), verifyEvery: verifyEvery)
    }

    @Test func createsFileAndPrivateFolderWhenPresent() throws {
        let scratch = try Scratch()
        var marker = marker(scratch)
        let result1 = marker.apply(present: true, now: start)
        #expect(result1)
        #expect(SecureFile.exists(marker.url))
        #expect(scratch.mode(marker.url) == 0o600)
        #expect(scratch.mode(marker.url.deletingLastPathComponent()) == 0o700)
        #expect(marker.onDisk == true)
        #expect(marker.lastError == nil)
    }

    @Test func removesFileWhenAway() throws {
        let scratch = try Scratch()
        var marker = marker(scratch)
        marker.apply(present: true, now: start)
        let result2 = marker.apply(present: false, now: start.addingTimeInterval(1))
        #expect(result2)
        #expect(!SecureFile.exists(marker.url))
        #expect(marker.onDisk == false)
    }

    @Test func firstApplyRemovesFileLeftByACrash() throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("NudgeLamp/present")
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try SecureFile.touch(url)

        var fresh = PresenceMarker(url: url)
        let result3 = fresh.apply(present: false, now: start)
        #expect(result3, "a stale file from an earlier run is cleared at once")
        #expect(!SecureFile.exists(url))
    }

    @Test func steadyStateDoesNotTouchDiskUntilVerifyIsDue() throws {
        let scratch = try Scratch()
        var marker = marker(scratch, verifyEvery: 30)
        marker.apply(present: true, now: start)

        // Something deletes the file behind our back. Within the verify window the cached state
        // is trusted, which proves the steady state does no file system calls.
        try SecureFile.remove(marker.url)
        for second in 1..<30 {
            let result4 = marker.apply(present: true, now: start.addingTimeInterval(Double(second)))
            #expect(!result4)
        }
        #expect(!SecureFile.exists(marker.url))

        // At the verify interval it notices and repairs.
        let result5 = marker.apply(present: true, now: start.addingTimeInterval(30))
        #expect(result5)
        #expect(SecureFile.exists(marker.url))
    }

    @Test func verifyRemovesFileSomethingElseCreatedWhileAway() throws {
        let scratch = try Scratch()
        var marker = marker(scratch, verifyEvery: 30)
        marker.apply(present: true, now: start)
        marker.apply(present: false, now: start.addingTimeInterval(1))
        try SecureFile.touch(marker.url)
        let result6 = marker.apply(present: false, now: start.addingTimeInterval(31))
        #expect(result6)
        #expect(!SecureFile.exists(marker.url))
    }

    @Test func stateChangeActsImmediatelyEvenInsideVerifyWindow() throws {
        let scratch = try Scratch()
        var marker = marker(scratch, verifyEvery: 3600)
        for step in 0..<20 {
            let present = step.isMultiple(of: 2)
            let result7 = marker.apply(present: present, now: start.addingTimeInterval(Double(step) * 0.1))
            #expect(result7)
            #expect(SecureFile.exists(marker.url) == present)
        }
    }

    @Test func clockGoingBackwardsForcesAVerify() throws {
        let scratch = try Scratch()
        var marker = marker(scratch, verifyEvery: 30)
        marker.apply(present: true, now: start)
        try SecureFile.remove(marker.url)
        let result8 = marker.apply(present: true, now: start.addingTimeInterval(-3600))
        #expect(result8)
        #expect(SecureFile.exists(marker.url))
    }

    @Test func symlinkPlantedAtMarkerPathIsNeverFollowed() throws {
        let scratch = try Scratch()
        var marker = marker(scratch)
        try SecureFile.ensurePrivateDirectory(marker.url.deletingLastPathComponent())
        let victim = scratch.file("important")
        try scratch.write("do not touch", to: victim, mode: 0o644)
        try FileManager.default.createSymbolicLink(at: marker.url, withDestinationURL: victim)

        marker.apply(present: true, now: start)
        #expect(!scratch.isSymlink(marker.url))
        marker.apply(present: false, now: start.addingTimeInterval(1))
        #expect(!SecureFile.exists(marker.url))
        #expect(try String(contentsOf: victim, encoding: .utf8) == "do not touch")
        #expect(scratch.mode(victim) == 0o644)
    }

    @Test func errorIsReportedAndRetriedNextTick() throws {
        let scratch = try Scratch()
        var marker = marker(scratch)
        // A folder where the marker should be cannot be replaced safely.
        try FileManager.default.createDirectory(at: marker.url, withIntermediateDirectories: true)
        let result9 = marker.apply(present: true, now: start)
        #expect(!result9)
        #expect(marker.lastError == .wrongType(marker.url.path))
        #expect(marker.onDisk == nil, "unknown state, so the next tick tries again")

        try FileManager.default.removeItem(at: marker.url)
        let result10 = marker.apply(present: true, now: start.addingTimeInterval(1))
        #expect(result10)
        #expect(marker.lastError == nil)
    }

    @Test func clearRemovesFileAndForcesNextApply() throws {
        let scratch = try Scratch()
        var marker = marker(scratch, verifyEvery: 3600)
        marker.apply(present: true, now: start)
        marker.clear()
        #expect(!SecureFile.exists(marker.url))
        let result11 = marker.apply(present: true, now: start.addingTimeInterval(1))
        #expect(result11, "wake from sleep restores it at once")
        #expect(SecureFile.exists(marker.url))
    }

    @Test func clearIsSafeWhenNothingWasWritten() throws {
        let scratch = try Scratch()
        var marker = marker(scratch)
        marker.clear()
        #expect(!SecureFile.exists(marker.url))
    }

    @Test func defaultPathHasNoShellSurprises() {
        let path = PresenceMarker.defaultURL.path
        #expect(path.hasSuffix("/Library/Application Support/NudgeLamp/present"))
        #expect(path.hasPrefix("/"))
    }
}

@Suite struct ClaudeSettingsTests {
    private let marker = URL(fileURLWithPath: "/Users/me/Library/Application Support/NudgeLamp/present")

    private func setup(_ json: String) -> ClaudeSettings.PresenceSetup {
        ClaudeSettings.presenceSetup(settings: Data(json.utf8), marker: marker)
    }

    @Test func readyWhenEnvNamesTheMarker() {
        #expect(setup(#"{"env":{"CLAUDE_CLIENT_PRESENCE_FILE":"/Users/me/Library/Application Support/NudgeLamp/present"}}"#) == .ready)
    }

    @Test func readyWhenPathIsWrittenLoosely() {
        #expect(setup(#"{"env":{"CLAUDE_CLIENT_PRESENCE_FILE":"/Users/me/Library/../Library/Application Support/NudgeLamp/./present"}}"#) == .ready)
    }

    @Test func missingWhenNoEnvOrNoKeyOrNoFile() {
        #expect(setup(#"{"model":"opus"}"#) == .missing)
        #expect(setup(#"{"env":{"OTHER":"1"}}"#) == .missing)
        #expect(ClaudeSettings.presenceSetup(settings: nil, marker: marker) == .missing)
    }

    @Test func otherFileWhenKeyPointsElsewhere() {
        #expect(setup(#"{"env":{"CLAUDE_CLIENT_PRESENCE_FILE":"/tmp/other-tool"}}"#) == .otherFile("/tmp/other-tool"))
    }

    @Test func wrongTypesAreNotMistakenForReady() {
        #expect(setup(#"{"env":{"CLAUDE_CLIENT_PRESENCE_FILE":42}}"#) == .otherFile("42"))
        #expect(setup(#"{"env":{"CLAUDE_CLIENT_PRESENCE_FILE":""}}"#) == .otherFile(""))
        #expect(setup(#"{"env":"CLAUDE_CLIENT_PRESENCE_FILE"}"#) == .missing)
    }

    @Test func brokenJsonIsUnreadable() {
        #expect(setup("{not json") == .unreadable)
        #expect(setup("[1,2,3]") == .unreadable)
        #expect(setup("") == .unreadable)
    }

    @Test func followsSettingsLinkButNeverBlocksOnAFifo() throws {
        let scratch = try Scratch()
        let real = scratch.file("dotfiles-settings.json")
        try scratch.write("{\"env\":{\"CLAUDE_CLIENT_PRESENCE_FILE\":\"\(marker.path)\"}}", to: real, mode: 0o644)
        let link = scratch.file("settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(ClaudeSettings.presenceSetup(marker: marker, settingsURL: link) == .ready)

        let fifo = scratch.file("fifo.json")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(ClaudeSettings.presenceSetup(marker: marker, settingsURL: fifo) == .unreadable)
    }

    @Test func readsSettingsFileFromDisk() throws {
        let scratch = try Scratch()
        let settings = scratch.file("settings.json")
        #expect(ClaudeSettings.presenceSetup(marker: marker, settingsURL: settings) == .missing)
        try scratch.write("{\"env\":{\"CLAUDE_CLIENT_PRESENCE_FILE\":\"\(marker.path)\"}}", to: settings)
        #expect(ClaudeSettings.presenceSetup(marker: marker, settingsURL: settings) == .ready)
    }

    @Test(arguments: [
        "/Users/me/Library/Application Support/NudgeLamp/present",
        #"/tmp/we"ird\path"#,
        "/tmp/new\nline",
        "/tmp/ünïcødé/✓",
    ])
    func snippetIsValidJsonForAnyPath(path: String) throws {
        let url = URL(fileURLWithPath: path)
        let snippet = ClaudeSettings.snippet(marker: url)
        #expect(snippet.hasPrefix("\"CLAUDE_CLIENT_PRESENCE_FILE\": \""))
        #expect(!snippet.contains("\\/"), "slashes stay readable")
        let parsed = try JSONSerialization.jsonObject(with: Data("{\(snippet)}".utf8)) as? [String: String]
        #expect(parsed?["CLAUDE_CLIENT_PRESENCE_FILE"] == url.path)
        // And the parsed snippet is recognised as ready.
        #expect(ClaudeSettings.presenceSetup(settings: Data("{\"env\":{\(snippet)}}".utf8), marker: url) == .ready)
    }
}

@Suite struct PresenceGuardTests {
    /// The scratch folder must outlive the test body, or its deinit deletes the file mid-test.
    private func withGuard(_ body: (PresenceGuard) throws -> Void) throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        try SecureFile.touch(url)
        try withExtendedLifetime(scratch) { try body(PresenceGuard(url: url, limit: 10)) }
    }

    @Test func removesFileWhenMainThreadStopsBeating() throws { try withGuard { guardian in
        guardian.beat(now: start)
        #expect(!guardian.check(now: start.addingTimeInterval(10)), "exactly at the limit is still fine")
        #expect(SecureFile.exists(guardian.url))
        #expect(guardian.check(now: start.addingTimeInterval(10.5)))
        #expect(!SecureFile.exists(guardian.url))
    } }

    @Test func keepsFileWhileBeatsArrive() throws { try withGuard { guardian in
        for second in stride(from: 0.0, to: 300, by: 5) {
            guardian.beat(now: start.addingTimeInterval(second))
            #expect(!guardian.check(now: start.addingTimeInterval(second + 4.9)))
        }
        #expect(SecureFile.exists(guardian.url))
    } }

    @Test func doesNothingBeforeTheFirstBeat() throws { try withGuard { guardian in
        #expect(!guardian.check(now: start.addingTimeInterval(1_000)))
        #expect(SecureFile.exists(guardian.url))
    } }

    @Test func missingFileIsNotAnError() throws { try withGuard { guardian in
        try SecureFile.remove(guardian.url)
        guardian.beat(now: start)
        #expect(!guardian.check(now: start.addingTimeInterval(60)))
    } }

    @Test func beatsFromManyThreadsAreSafe() async throws {
        let scratch = try Scratch()
        let guardian = PresenceGuard(url: scratch.file("present"), limit: 10)
        try SecureFile.touch(guardian.url)
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for step in 0..<1_000 {
                        guardian.beat(now: start.addingTimeInterval(Double(worker * 1_000 + step) / 1_000))
                        _ = guardian.check(now: start)
                    }
                }
            }
        }
        #expect(SecureFile.exists(guardian.url))
        withExtendedLifetime(scratch) {}
    }

    @Test func handlesEveryCrashAndStopSignalButNotSigkill() {
        let handled = Set(PresenceGuard.handledSignals)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP] {
            #expect(handled.contains(signal))
        }
        #expect(!handled.contains(SIGKILL), "SIGKILL cannot be caught; listing it would hide that")
    }
}

@Suite struct PresenceSweepTests {
    private let alive: (pid_t) -> Bool = { _ in true }
    private let dead: (pid_t) -> Bool = { _ in false }

    @Test func noFileMeansNothingToDo() {
        #expect(PresenceSweep.decide(exists: false, contents: nil, isNudgeLamp: alive) == .nothing)
    }

    @Test func liveOwnerIsWatched() {
        #expect(PresenceSweep.decide(exists: true, contents: Data("4242\n".utf8), isNudgeLamp: alive) == .watch(4242))
    }

    @Test func deadOwnerOrStrangerMeansRemove() {
        #expect(PresenceSweep.decide(exists: true, contents: Data("4242\n".utf8), isNudgeLamp: dead) == .remove)
    }

    @Test(arguments: ["", "\n", "abc", "0", "1", "-5", "99999999999999", "12 34", "4242abc"])
    func unreadableOrNonsenseContentsMeanRemove(text: String) {
        #expect(PresenceSweep.decide(exists: true, contents: Data(text.utf8), isNudgeLamp: alive) == .remove)
    }

    @Test func unreadableFileMeansRemove() {
        #expect(PresenceSweep.decide(exists: true, contents: nil, isNudgeLamp: alive) == .remove)
        #expect(PresenceSweep.decide(exists: true, contents: Data([0xFF, 0xFE]), isNudgeLamp: alive) == .remove)
    }

    @Test func onlyLiveProcessesNamedNudgeLampCount() throws {
        #expect(!PresenceSweep.isNudgeLamp(getpid()), "the test runner is not Nudge Lamp")
        #expect(!PresenceSweep.isNudgeLamp(1), "launchd is not Nudge Lamp")
        #expect(!PresenceSweep.isNudgeLamp(99_999_999))

        let (scratch, process) = try startFakeNudgeLamp()
        defer { kill(process.processIdentifier, SIGKILL) }
        #expect(PresenceSweep.isNudgeLamp(process.processIdentifier))
        usleep(300_000)
        #expect(process.isRunning, "the fake must stay alive, or the other tests prove nothing")
        #expect(PresenceSweep.isNudgeLamp(process.processIdentifier))
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        #expect(!PresenceSweep.isNudgeLamp(process.processIdentifier))
        withExtendedLifetime(scratch) {}
    }

    @Test func markerFileNamesItsOwner() throws {
        let scratch = try Scratch()
        var marker = PresenceMarker(url: scratch.url.appendingPathComponent("NudgeLamp/present"), owner: 4242)
        marker.apply(present: true, now: start)
        #expect(try String(contentsOf: marker.url, encoding: .utf8) == "4242\n")
        #expect(scratch.mode(marker.url) == 0o600)
        let defaultOwner = PresenceMarker(url: marker.url)
        #expect(defaultOwner.owner == getpid())
    }

    @Test func launchdJobIsWellFormed() throws {
        let executable = URL(fileURLWithPath: "/Users/me/Applications/Nudge Lamp.app/Contents/MacOS/NudgeLamp")
        let marker = URL(fileURLWithPath: "/Users/me/Library/Application Support/NudgeLamp/present")
        let data = try PresenceSweep.plist(executable: executable, marker: marker)
        let job = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(job["Label"] as? String == PresenceSweep.label)
        #expect(job["ProgramArguments"] as? [String] == [executable.path, "--presence-sweep"])
        let keepAlive = try #require(job["KeepAlive"] as? [String: Any])
        #expect((keepAlive["PathState"] as? [String: Bool]) == [marker.path: true], "runs only while the file exists")
        #expect(job["RunAtLoad"] == nil)
        #expect((job["ThrottleInterval"] as? Int ?? 0) >= 1, "a failing sweeper cannot spin")
        #expect(job["ProcessType"] as? String == "Background")
        #expect(!String(decoding: data, as: UTF8.self).contains("~"), "launchd does not expand ~")
    }
}

/// A real process whose name is NudgeLamp: a copy of /bin/sleep. The copy loses Apple's
/// platform signature, and macOS kills an invalidly signed binary, so it is re-signed ad hoc.
func startFakeNudgeLamp() throws -> (Scratch, Process) {
    let scratch = try Scratch()
    let binary = scratch.file("NudgeLamp")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["--force", "--sign", "-", binary.path]
    sign.standardOutput = FileHandle.nullDevice
    sign.standardError = FileHandle.nullDevice
    try sign.run()
    sign.waitUntilExit()
    precondition(sign.terminationStatus == 0, "codesign failed")
    let process = Process()
    process.executableURL = binary
    process.arguments = ["30"]
    try process.run()
    return (scratch, process)
}

@Suite(.serialized) struct WatchExitOwnershipTests {
    /// Two copies running at once: when one exits, it must not delete the other's file.
    @Test func fileOfAnotherLiveNudgeLampIsLeftAlone() async throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        let (fakeScratch, other) = try startFakeNudgeLamp()
        defer { kill(other.processIdentifier, SIGKILL) }
        try SecureFile.replace(url, with: Data("\(other.processIdentifier)\n".utf8))
        #expect(PresenceSweep.isNudgeLamp(other.processIdentifier))

        let watched = Process()
        watched.executableURL = URL(fileURLWithPath: "/bin/sleep")
        watched.arguments = ["30"]
        try watched.run()
        let done = Mutex(false)
        let source = PresenceGuard(url: url).watchExit(of: watched.processIdentifier, queue: .global()) {
            done.withLock { $0 = true }
        }
        kill(watched.processIdentifier, SIGKILL)
        for _ in 0..<100 where !done.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done.withLock { $0 })
        #expect(SecureFile.exists(url), "the other copy still owns it")
        #expect(other.isRunning, "and the other copy really was alive throughout")
        withExtendedLifetime((source, fakeScratch, scratch)) {}
    }

    @Test func fileOfTheWatchedProcessIsRemoved() async throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        let (fakeScratch, owner) = try startFakeNudgeLamp()
        defer { kill(owner.processIdentifier, SIGKILL) }
        try SecureFile.replace(url, with: Data("\(owner.processIdentifier)\n".utf8))

        let source = PresenceGuard(url: url).watchExit(of: owner.processIdentifier, queue: .global())
        try await Task.sleep(for: .milliseconds(50))
        #expect(SecureFile.exists(url), "kept while the owner lives")
        kill(owner.processIdentifier, SIGKILL)
        for _ in 0..<100 where SecureFile.exists(url) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!SecureFile.exists(url))
        withExtendedLifetime((source, fakeScratch, scratch)) {}
    }
}
