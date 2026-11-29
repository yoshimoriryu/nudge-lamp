import Darwin
import Foundation
import Synchronization
import Testing
@testable import NudgeLampCore

/// A fake network: records requests and lets each test decide when and how they finish.
private final class FakeSender {
    var pending: [(request: URLRequest, done: (Result<Void, Ntfy.SendError>) -> Void)] = []
    var sent: [URLRequest] = []

    lazy var send: PhoneEngine.Sender = { [unowned self] request, done in
        self.sent.append(request)
        self.pending.append((request, done))
    }

    func finishAll(_ result: Result<Void, Ntfy.SendError>) {
        let batch = pending
        pending.removeAll()
        batch.forEach { $0.done(result) }
    }

    func body(_ index: Int) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: sent[index].httpBody ?? Data())) as? [String: Any] ?? [:]
    }
}

private let here = PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 1)
private let gone = PresenceInput(screenLocked: true, asleep: false, secondsSinceInput: 1)
private let config = try! NtfyConfig(topic: "nudge-abcdefghijklmnopqrstuvwxyz").validated()

/// An engine on a scratch folder with a controllable clock.
private final class Rig {
    let scratch: Scratch
    let fake = FakeSender()
    var now = start
    var engine: PhoneEngine!

    init(_ options: PhoneEngine.Options = .init(pushOn: true, grace: 30)) throws {
        scratch = try Scratch()
        engine = PhoneEngine(
            markerURL: scratch.url.appendingPathComponent("NudgeLamp/present"),
            options: options,
            sender: fake.send,
            clock: { [unowned self] in self.now }
        )
        engine.start()
        engine.setConfig(config)
    }

    var fileExists: Bool { SecureFile.exists(engine.markerURL) }

    /// One app tick: presence first, then pushes, then the clock moves on a second.
    func tick(_ input: PresenceInput, _ views: [SessionView], seconds: Int = 1) {
        for _ in 0..<seconds {
            engine.applyPresence(input, now: now)
            engine.pushIfDue(views, now: now)
            now.addTimeInterval(1)
        }
    }
}

@Suite struct PhoneEnginePresenceTests {
    @Test func fileFollowsPresence() throws {
        let rig = try Rig()
        rig.tick(here, [])
        #expect(rig.fileExists)
        #expect(rig.engine.muting)
        rig.tick(gone, [])
        #expect(!rig.fileExists)
        #expect(!rig.engine.muting)
    }

    @Test func switchingPresenceOffRemovesFileAtOnce() throws {
        let rig = try Rig()
        rig.tick(here, [])
        rig.engine.options.presenceOn = false
        #expect(!rig.fileExists, "no tick needed")
        rig.tick(here, [], seconds: 60)
        #expect(!rig.fileExists)
    }

    @Test func startClearsFileFromEarlierRun() throws {
        let scratch = try Scratch()
        let url = scratch.url.appendingPathComponent("NudgeLamp/present")
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try SecureFile.touch(url)
        let engine = PhoneEngine(markerURL: url, sender: { _, _ in }, clock: { start })
        engine.start()
        #expect(!SecureFile.exists(url))
    }

    @Test func shutdownRemovesFile() throws {
        let rig = try Rig()
        rig.tick(here, [])
        rig.engine.shutdown()
        #expect(!rig.fileExists)
    }

    @Test func awayAfterOptionIsUsed() throws {
        let rig = try Rig(.init(awayAfter: 60))
        rig.tick(PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 59), [])
        #expect(rig.fileExists)
        rig.tick(PresenceInput(screenLocked: false, asleep: false, secondsSinceInput: 61), [])
        #expect(!rig.fileExists)
    }
}

@Suite struct PhoneEnginePushTests {
    private let blocked = [sessionView(.blocked, name: "deploy", waitingFor: "permission prompt")]

    @Test func pushesOnceWhenAwayAndNeverWhenHere() throws {
        let rig = try Rig()
        rig.tick(here, blocked, seconds: 120)
        #expect(rig.fake.sent.isEmpty)

        let fresh = try Rig()
        fresh.tick(gone, blocked, seconds: 31)
        #expect(fresh.fake.sent.count == 1)
        fresh.fake.finishAll(.success(()))
        fresh.tick(gone, blocked, seconds: 600)
        #expect(fresh.fake.sent.count == 1)
        #expect(fresh.engine.status?.hasPrefix("Pushed at") == true)
    }

    @Test func nothingWithoutConfigOrWhenOff() throws {
        let off = try Rig(.init(pushOn: false, grace: 0))
        off.tick(gone, blocked, seconds: 100)
        #expect(off.fake.sent.isEmpty)

        let noConfig = try Rig(.init(pushOn: true, grace: 0))
        noConfig.engine.setConfig(nil)
        noConfig.tick(gone, blocked, seconds: 100)
        #expect(noConfig.fake.sent.isEmpty)
    }

    @Test func failedSendIsRetriedAfterBackoffNotDropped() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0))
        rig.tick(gone, blocked)
        #expect(rig.fake.sent.count == 1)
        rig.fake.finishAll(.failure(.http(503)))
        #expect(rig.engine.status?.contains("HTTP 503") == true)
        #expect(rig.engine.status?.contains("Will retry") == true)

        rig.tick(gone, blocked, seconds: 29)
        #expect(rig.fake.sent.count == 1, "waits out the 30 s backoff")
        rig.tick(gone, blocked, seconds: 2)
        #expect(rig.fake.sent.count == 2, "then tries again")
        rig.fake.finishAll(.success(()))
        rig.tick(gone, blocked, seconds: 600)
        #expect(rig.fake.sent.count == 2, "delivered, so done")
    }

    @Test func networkErrorAfterWakeIsRetried() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0))
        rig.tick(gone, blocked)
        rig.fake.finishAll(.failure(.network(.notConnectedToInternet)))
        rig.tick(gone, blocked, seconds: 31)
        #expect(rig.fake.sent.count == 2)
    }

    @Test func requestsStillOutAreNotDuplicated() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0))
        rig.tick(gone, blocked, seconds: 300)
        #expect(rig.fake.sent.count == 1, "the server never answered, and nothing piles up")
        #expect(rig.engine.inFlight == 1)
    }

    @Test func inFlightIsCappedAndEverySessionIsStillDelivered() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0, includeNames: true))
        // A new session starts waiting every second while the server hangs.
        for index in 0..<10 {
            rig.tick(gone, (0...index).map { sessionView(.blocked, id: "s\($0)", name: "job\($0)") })
        }
        #expect(rig.engine.inFlight == PhoneEngine.maxInFlight)
        #expect(rig.fake.sent.count == PhoneEngine.maxInFlight)
        #expect(rig.engine.status == "Holding pushes: earlier ones are still sending")

        // The hung requests time out. From then on the server works.
        rig.fake.finishAll(.failure(.network(.timedOut)))
        #expect(rig.engine.inFlight == 0)
        let all = (0..<10).map { sessionView(.blocked, id: "s\($0)", name: "job\($0)") }
        for _ in 0..<1_800 {
            rig.tick(gone, all)
            rig.fake.finishAll(.success(()))
        }
        // Count sessions in the pushes that succeeded (all after the first three hung ones).
        // Every session, including the ones held back by the cap, arrives exactly once.
        let counts = rig.fake.sent.indices.dropFirst(PhoneEngine.maxInFlight).map { index -> Int in
            let title = rig.fake.body(index)["title"] as? String ?? ""
            if title.hasPrefix("A Claude Code session") { return 1 }
            return Int(title.split(separator: " ").first ?? "") ?? 0
        }
        #expect(counts.reduce(0, +) == 10, "pushes covered \(counts)")
    }

    @Test func switchingOffAndOnRestartsTheWait() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30))
        // A prompt has waited ten minutes while you sat at the Mac.
        rig.tick(here, blocked, seconds: 600)
        rig.engine.options.pushOn = false
        rig.engine.options.pushOn = true
        rig.tick(gone, blocked, seconds: 29)
        #expect(rig.fake.sent.isEmpty, "the wait counts again from switching on")
        rig.tick(gone, blocked, seconds: 2)
        #expect(rig.fake.sent.count == 1)
    }

    @Test func switchingOnDoesNotBurstForOldWaits() throws {
        let rig = try Rig(.init(pushOn: false, grace: 30))
        rig.tick(gone, blocked, seconds: 600)
        rig.engine.options.pushOn = true
        rig.tick(gone, blocked, seconds: 29)
        #expect(rig.fake.sent.isEmpty, "the wait counts from the moment pushes were switched on")
        rig.tick(gone, blocked, seconds: 2)
        #expect(rig.fake.sent.count == 1)
    }

    @Test func settingsComingBackDoNotFireAtOnce() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30))
        // The prompt is tracked, then the settings file breaks for ten minutes and is fixed.
        rig.tick(here, blocked, seconds: 5)
        rig.engine.setConfig(nil)
        rig.tick(here, blocked, seconds: 600)
        rig.engine.setConfig(config)
        rig.tick(gone, blocked, seconds: 29)
        #expect(rig.fake.sent.isEmpty)
        rig.tick(gone, blocked, seconds: 2)
        #expect(rig.fake.sent.count == 1)
    }

    @Test func sameConfigAgainDoesNotResetEpisodes() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0))
        rig.tick(gone, blocked)
        rig.fake.finishAll(.success(()))
        // The menu rereads the file every time it opens.
        rig.engine.setConfig(config)
        rig.tick(gone, blocked, seconds: 600)
        #expect(rig.fake.sent.count == 1)
    }

    @Test func namesOnlyWhenAsked() throws {
        let quiet = try Rig(.init(pushOn: true, grace: 0))
        quiet.tick(gone, blocked)
        #expect(!(quiet.fake.body(0)["message"] as? String ?? "").contains("deploy"))

        let named = try Rig(.init(pushOn: true, grace: 0, includeNames: true))
        named.tick(gone, blocked)
        #expect((named.fake.body(0)["message"] as? String)?.contains("deploy: waiting for permission prompt") == true)
    }

    @Test func folderNeverLeavesTheMac() throws {
        let rig = try Rig(.init(pushOn: true, grace: 0, includeNames: true))
        rig.tick(gone, blocked)
        let text = String(decoding: rig.fake.sent[0].httpBody ?? Data(), as: UTF8.self)
        #expect(!text.contains("/Users/someone"))
    }

    @Test func testPushIgnoresPresenceAndReportsResult() throws {
        let rig = try Rig(.init(pushOn: false))
        rig.tick(here, [])
        rig.engine.sendTest()
        #expect(rig.fake.sent.count == 1)
        #expect(rig.engine.status == "Sending test push…")
        rig.fake.finishAll(.failure(.http(403)))
        #expect(rig.engine.status?.contains("HTTP 403") == true)
    }

    @Test func testPushWithoutConfigDoesNothing() throws {
        let rig = try Rig()
        rig.engine.setConfig(nil)
        rig.engine.sendTest()
        #expect(rig.fake.sent.isEmpty)
    }

    @Test func lateCompletionAfterEngineIsGoneIsSafe() throws {
        let fake = FakeSender()
        let scratch = try Scratch()
        var engine: PhoneEngine? = PhoneEngine(
            markerURL: scratch.file("present"),
            options: .init(pushOn: true, grace: 0),
            sender: fake.send,
            clock: { start }
        )
        engine?.setConfig(config)
        engine?.applyPresence(gone, now: start)
        engine?.pushIfDue([sessionView(.blocked)], now: start)
        engine = nil
        fake.finishAll(.success(()))
        #expect(fake.sent.count == 1)
    }
}

@Suite struct PhoneEngineScopeTests {
    private let blocked = [sessionView(.blocked)]

    /// The gap: a prompt that appears just after you walk away, while the file still says
    /// "present", so Claude Code skips its push and never checks again.
    @Test func onlyMutedCoversTheGapAfterYouWalkAway() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30, scope: .onlyMuted))
        rig.tick(here, [], seconds: 5)
        // The prompt appears while the file exists: the Claude app stays quiet.
        rig.tick(here, blocked, seconds: 1)
        #expect(rig.engine.muting)
        // You have left; two minutes later the file is gone, but Claude Code will not retry.
        rig.tick(gone, blocked, seconds: 40)
        #expect(rig.fake.sent.count == 1, "ntfy fills in for the skipped push")
    }

    @Test func onlyMutedLeavesWaitsTheClaudeAppPushedAlone() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30, scope: .onlyMuted))
        // The prompt appears after the file is gone, so the Claude app pushed it itself.
        rig.tick(gone, blocked, seconds: 600)
        #expect(rig.fake.sent.isEmpty, "no duplicate push")
    }

    @Test func onlyMutedWithPresenceOffNeverPushes() throws {
        let rig = try Rig(.init(presenceOn: false, pushOn: true, grace: 0, scope: .onlyMuted))
        rig.tick(here, blocked, seconds: 5)
        rig.tick(gone, blocked, seconds: 600)
        #expect(rig.fake.sent.isEmpty, "with no file nothing was muted")
    }

    @Test func everyWaitPushesBoth() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30, scope: .everyWait))
        rig.tick(here, [sessionView(.blocked, id: "a")], seconds: 1)
        rig.tick(gone, [sessionView(.blocked, id: "a"), sessionView(.blocked, id: "b")], seconds: 600)
        // "a" began while muted and "b" while away: every-wait pushes both, each once.
        #expect(rig.fake.sent.count == 2)
    }
}

@Suite(.serialized) struct PresenceGuardProcessTests {
    /// What a force quit does: SIGKILL, which the app itself can never catch.
    @Test func watcherRemovesFileWhenWatchedProcessIsKilled() async throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        try SecureFile.touch(url)

        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: "/bin/sleep")
        victim.arguments = ["30"]
        try victim.run()
        defer { if victim.isRunning { kill(victim.processIdentifier, SIGKILL) } }

        let exited = Mutex(false)
        let watcher = PresenceGuard(url: url)
        let source = watcher.watchExit(of: victim.processIdentifier, queue: .global()) {
            exited.withLock { $0 = true }
        }
        #expect(source != nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(SecureFile.exists(url), "kept while the process lives")

        kill(victim.processIdentifier, SIGKILL)
        for _ in 0..<100 where SecureFile.exists(url) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!SecureFile.exists(url))
        #expect(exited.withLock { $0 })
        withExtendedLifetime(source) {}
    }

    @Test func watcherOfAlreadyDeadProcessCleansUpAtOnce() async throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        try SecureFile.touch(url)

        let victim = Process()
        victim.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try victim.run()
        victim.waitUntilExit()

        let calls = Mutex(0)
        let source = PresenceGuard(url: url).watchExit(of: victim.processIdentifier, queue: .global()) {
            calls.withLock { $0 += 1 }
        }
        #expect(source == nil)
        #expect(!SecureFile.exists(url))
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.withLock { $0 } == 1, "cleanup runs exactly once")
    }

    /// Runs the real C signal handler. SIGWINCH is ignored by default, so after the handler
    /// removes the file and re-raises, the test process carries on. The signal is sent to the
    /// whole process, as pkill and logout do; worker threads block it, a free thread takes it.
    @Test func signalHandlerRemovesFileAndRestoresDefault() async throws {
        let scratch = try Scratch()
        let url = scratch.file("present")
        try SecureFile.touch(url)
        let guardian = PresenceGuard(url: url)
        guardian.installSignalHandlers([SIGWINCH])

        kill(getpid(), SIGWINCH)
        for _ in 0..<100 where SecureFile.exists(url) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!SecureFile.exists(url))

        // SA_RESETHAND put the default back, so a second signal does nothing to a new file.
        try SecureFile.touch(url)
        kill(getpid(), SIGWINCH)
        try await Task.sleep(for: .milliseconds(200))
        #expect(SecureFile.exists(url))
        withExtendedLifetime(scratch) {}
    }

    @Test func zombieCountsAsGone() throws {
        // Start a child and let it exit without reaping it: posix_spawn plus no waitpid.
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, nil) == 0)
        var spins = 0
        while !PresenceGuard.isGone(pid) && spins < 500 {
            usleep(2_000)
            spins += 1
        }
        #expect(kill(pid, 0) == 0, "a zombie still answers kill(pid, 0)")
        #expect(PresenceGuard.isGone(pid), "but it is gone")
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        #expect(PresenceGuard.isGone(pid))
        #expect(!PresenceGuard.isGone(getpid()))
    }
}

@Suite struct GapCoverageTests {
    /// The default ntfy mode also covers the gap: a prompt that appears while the presence file
    /// still mutes the Claude app is pushed through ntfy once you are away.
    @Test func defaultModeCoversPromptsMutedJustAfterYouLeave() throws {
        let rig = try Rig(.init(pushOn: true, grace: 30, scope: .everyWait))
        rig.tick(here, [], seconds: 5)
        rig.tick(here, [sessionView(.blocked)], seconds: 1)
        #expect(rig.engine.muting, "the Claude app skipped this prompt")
        rig.tick(gone, [sessionView(.blocked)], seconds: 40)
        #expect(rig.fake.sent.count == 1)
    }
}

/// Sends one real push through NtfyClient to ntfy.sh on a fresh random topic and reads it back
/// from ntfy's own API. Off by default; run with NUDGE_LAMP_LIVE_NTFY=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["NUDGE_LAMP_LIVE_NTFY"] == "1"))
struct LiveNtfyTests {
    @Test func pushReachesNtfyAndReadsBackIntact() async throws {
        let topic = NtfyConfig.randomTopic()
        let config = try NtfyConfig(topic: topic).validated()
        let content = PushContent(title: "Test from Nudge Lamp", body: "Live check.\nSecond line.", priority: 3, tags: ["bulb"])
        let request = Ntfy.request(config, content: content)
        #expect(request.url?.absoluteString == "https://ntfy.sh/", "the topic is not in the URL")

        let sent = await NtfyClient().send(request)
        #expect(sent.isSuccess, "\(String(describing: sent.failure))")

        let poll = URL(string: "https://ntfy.sh/\(topic)/json?poll=1&since=all")!
        let (data, _) = try await URLSession.shared.data(from: poll)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        let messages = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let message = try #require(messages.first { $0["event"] as? String == "message" })
        #expect(message["title"] as? String == content.title)
        #expect(message["message"] as? String == content.body)
        #expect(message["priority"] as? Int == 3)
        #expect(message["tags"] as? [String] == ["bulb"])
        #expect(messages.filter { $0["event"] as? String == "message" }.count == 1, "exactly one push")
    }
}
