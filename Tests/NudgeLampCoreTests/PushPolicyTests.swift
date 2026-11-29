import Foundation
import Testing
@testable import NudgeLampCore

extension PushPolicy {
    /// One tick where every batch is delivered at once, as with a healthy server.
    mutating func tick(_ views: [SessionView], away: Bool, now: Date) -> [PushItem] {
        guard let batch = update(views, away: away, now: now) else { return [] }
        delivered(batch, now: now)
        return batch.items
    }
}

/// Drives a policy through time, one call per simulated second like the app's timer.
private struct Clock {
    var policy: PushPolicy
    var now = start

    init(_ settings: PushPolicy.Settings = .init(grace: 30, sessionCooldown: 120, burst: 5, refillEvery: 120)) {
        policy = PushPolicy(settings: settings)
    }

    /// Ticks once per second for `seconds`, returning every non-empty push.
    mutating func run(_ seconds: Int, _ views: [SessionView], away: Bool) -> [[PushItem]] {
        var pushes: [[PushItem]] = []
        for _ in 0..<seconds {
            let items = policy.tick(views, away: away, now: now)
            if !items.isEmpty { pushes.append(items) }
            now.addTimeInterval(1)
        }
        return pushes
    }
}

@Suite struct PushPolicyTests {
    @Test func blockedSessionPushesOnceAfterGraceWhileAway() {
        var clock = Clock()
        let blocked = [sessionView(.blocked, waitingFor: "permission prompt")]
        let early = clock.run(30, blocked, away: true)
        #expect(early.isEmpty, "nothing inside the 30 s grace period")

        let pushes = clock.run(600, blocked, away: true)
        #expect(pushes.count == 1)
        #expect(pushes.first == [PushItem(sessionId: "s1", state: .blocked, name: "session-s1", waitingFor: "permission prompt")])
    }

    @Test func graceBoundaryIsExact() {
        var policy = PushPolicy(settings: .init(grace: 30))
        let blocked = [sessionView(.blocked)]
        let result1 = policy.tick(blocked, away: true, now: start)
        #expect(result1.isEmpty)
        let result2 = policy.tick(blocked, away: true, now: start.addingTimeInterval(29.999))
        #expect(result2.isEmpty)
        let result3 = policy.tick(blocked, away: true, now: start.addingTimeInterval(30))
        #expect(result3.count == 1)
    }

    @Test func promptAnsweredWithinGraceNeverPushes() {
        var clock = Clock()
        _ = clock.run(20, [sessionView(.blocked)], away: true)
        let after = clock.run(600, [sessionView(.working)], away: true)
        #expect(after.isEmpty)
    }

    @Test func neverPushesWhileUserIsPresent() {
        var clock = Clock()
        let result4 = clock.run(3600, [sessionView(.blocked)], away: false)
        #expect(result4.isEmpty)
    }

    @Test func pushesAsSoonAsUserLeavesAnAlreadyOldPrompt() {
        var clock = Clock()
        _ = clock.run(300, [sessionView(.blocked)], away: false)
        let first = clock.policy.tick([sessionView(.blocked)], away: true, now: clock.now)
        #expect(first.count == 1, "the prompt is already older than the grace period")
    }

    @Test func comingBackAndLeavingAgainDoesNotRepushSameEpisode() {
        var clock = Clock()
        let blocked = [sessionView(.blocked)]
        let result5 = clock.run(60, blocked, away: true)
        #expect(result5.count == 1)
        _ = clock.run(60, blocked, away: false)
        let result6 = clock.run(3600, blocked, away: true)
        #expect(result6.isEmpty)
    }

    @Test func newEpisodeAfterCooldownPushesAgain() {
        var clock = Clock()
        let result7 = clock.run(60, [sessionView(.blocked)], away: true)
        #expect(result7.count == 1)
        _ = clock.run(10, [sessionView(.working)], away: true)
        // A second prompt 70 s after the first push: held by the 120 s cooldown, then sent.
        let second = clock.run(200, [sessionView(.blocked)], away: true)
        #expect(second.count == 1)
    }

    @Test func runOfQuickPromptsSendsOnePushNotMany() {
        var clock = Clock()
        var pushes = 0
        // Twenty prompts, each blocked 35 s then answered by an auto-approve hook or another device.
        for _ in 0..<20 {
            pushes += clock.run(35, [sessionView(.blocked)], away: true).count
            pushes += clock.run(2, [sessionView(.working)], away: true).count
        }
        // 740 s of prompts with a 120 s cooldown: at most one push per 120 s window.
        #expect(pushes >= 1)
        #expect(pushes <= 740 / 120 + 1)
    }

    @Test func pendingEpisodeHeldByCooldownIsDeliveredNotDropped() {
        var clock = Clock()
        let result8 = clock.run(30 + 1, [sessionView(.blocked)], away: true)
        #expect(result8.count == 1)
        _ = clock.run(1, [sessionView(.working)], away: true)
        _ = clock.run(40, [sessionView(.blocked)], away: true)
        #expect(clock.policy.pendingCount == 1, "due, but inside the cooldown")
        let later = clock.run(120, [sessionView(.blocked)], away: true)
        #expect(later.count == 1)
        #expect(clock.policy.pendingCount == 0)
    }

    @Test func finishedIsIgnoredUnlessEnabled() {
        var off = Clock()
        let result9 = off.run(600, [sessionView(.finished)], away: true)
        #expect(result9.isEmpty)

        var on = Clock(.init(grace: 30, includeFinished: true))
        let pushes = on.run(600, [sessionView(.finished)], away: true)
        #expect(pushes.count == 1)
        #expect(pushes.first?.first?.state == .finished)
        #expect(pushes.first?.first?.waitingFor == nil)
    }

    @Test func workingAndIdleNeverPush() {
        var clock = Clock(.init(grace: 0, includeFinished: true))
        let result10 = clock.run(600, [sessionView(.working), sessionView(.idle, id: "s2")], away: true)
        #expect(result10.isEmpty)
    }

    @Test func sessionsDueTogetherAreCoalescedIntoOnePushSortedByUrgency() {
        var clock = Clock(.init(grace: 30, includeFinished: true))
        let views = [
            sessionView(.finished, id: "a", name: "zeta"),
            sessionView(.blocked, id: "b", name: "beta"),
            sessionView(.blocked, id: "c", name: "Alpha"),
        ]
        let pushes = clock.run(100, views, away: true)
        #expect(pushes.count == 1)
        #expect(pushes.first?.map(\.name) == ["Alpha", "beta", "zeta"])
    }

    @Test func rateLimitCapsBurstAndRefillsSlowly() {
        var clock = Clock(.init(grace: 0, sessionCooldown: 0, burst: 3, refillEvery: 60))
        var sent = 0
        // A new session starts needing you every second for 30 s: far more than the burst.
        for second in 0..<30 {
            let views = (0...second).map { sessionView(.blocked, id: "s\($0)") }
            sent += clock.policy.tick(views, away: true, now: clock.now).isEmpty ? 0 : 1
            clock.now.addTimeInterval(1)
        }
        #expect(sent == 3, "burst of 3, no refill within 30 s")
        #expect(clock.policy.pendingCount == 27, "the rest wait for a token")

        // One token after 60 s carries every pending session in one push.
        let all = (0..<30).map { sessionView(.blocked, id: "s\($0)") }
        let pushes = clock.run(60, all, away: true)
        #expect(pushes.count == 1)
        #expect(pushes.first?.count == 27)
    }

    @Test func tokensNeverExceedBurstAfterLongQuiet() {
        var clock = Clock(.init(grace: 0, sessionCooldown: 0, burst: 2, refillEvery: 1))
        _ = clock.run(10_000, [], away: true)
        var sent = 0
        for index in 0..<10 {
            sent += clock.policy.tick([sessionView(.blocked, id: "n\(index)")], away: true, now: clock.now).isEmpty ? 0 : 1
        }
        #expect(sent == 2, "same instant, so only the stored burst is available")
    }

    @Test func endedSessionsAreForgotten() {
        var clock = Clock()
        let result11 = clock.run(60, [sessionView(.blocked)], away: true)
        #expect(result11.count == 1)
        _ = clock.run(1, [], away: true)
        // The same ID coming back (unlikely, but IDs are just strings) is a fresh session.
        let again = clock.run(200, [sessionView(.blocked)], away: true)
        #expect(again.count == 1)
    }

    @Test func blockedToFinishedIsANewEpisode() {
        var clock = Clock(.init(grace: 30, includeFinished: true, sessionCooldown: 0))
        let result12 = clock.run(60, [sessionView(.blocked)], away: true)
        #expect(result12.count == 1)
        let result13 = clock.run(60, [sessionView(.finished)], away: true)
        #expect(result13.count == 1)
    }

    @Test func clockJumpingBackwardsNeitherCrashesNorStalls() {
        var policy = PushPolicy(settings: .init(grace: 30))
        let blocked = [sessionView(.blocked)]
        _ = policy.tick(blocked, away: true, now: start)
        let past = start.addingTimeInterval(-86_400)
        let result14 = policy.tick(blocked, away: true, now: past)
        #expect(result14.isEmpty)
        let result15 = policy.tick(blocked, away: true, now: past.addingTimeInterval(30))
        #expect(result15.count == 1,
                "the episode restarts at the new time instead of waiting a day")
    }

    @Test func resetForgetsEpisodesSoSwitchingOnDoesNotBurst() {
        var clock = Clock()
        _ = clock.run(10, [sessionView(.blocked)], away: false)
        clock.policy.reset()
        // Already waiting for ages, but pushes were just switched on: wait a grace period first.
        let result16 = clock.policy.tick([sessionView(.blocked)], away: true, now: clock.now.addingTimeInterval(600))
        #expect(result16.isEmpty)
    }

    @Test func zeroOrNegativeSettingsDoNotCrash() {
        var policy = PushPolicy(settings: .init(grace: -5, sessionCooldown: -1, burst: -3, refillEvery: 0))
        for second in 0..<100 {
            let result17 = policy.tick([sessionView(.blocked)], away: true, now: start.addingTimeInterval(Double(second)))
            #expect(result17.isEmpty,
                    "a burst below one sends nothing, which is the safe failure")
        }
    }

    @Test func manySessionsStayFast() {
        var policy = PushPolicy(settings: .init(grace: 30, includeFinished: true))
        let views = (0..<2_000).map { index in
            sessionView(index.isMultiple(of: 3) ? .working : (index.isMultiple(of: 2) ? .blocked : .finished), id: "s\(index)")
        }
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for second in 0..<200 {
                _ = policy.tick(views, away: second > 100, now: start.addingTimeInterval(Double(second)))
            }
        }
        // 400,000 session updates. The bound is loose on purpose, so a busy machine does not
        // fail it, while an accidental quadratic pass (800 million steps) still would.
        #expect(elapsed < .seconds(5), "took \(elapsed)")
    }
}

@Suite struct PushDeliveryTests {
    private let blocked = [sessionView(.blocked)]

    @Test func batchInFlightIsNotSentAgain() throws {
        var policy = PushPolicy(settings: .init(grace: 0))
        let step1 = policy.update(blocked, away: true, now: start)
        let batch = try #require(step1)
        for second in 1...60 {
            let again = policy.update(blocked, away: true, now: start.addingTimeInterval(Double(second)))
            #expect(again == nil, "still waiting for the first request at \(second) s")
        }
        policy.delivered(batch, now: start.addingTimeInterval(61))
        #expect(policy.pendingCount == 0)
    }

    @Test func failedBatchIsRetriedWithDoublingBackoff() throws {
        var policy = PushPolicy(settings: .init(grace: 0, burst: 100, refillEvery: 1, retryAfter: 30, maxRetryAfter: 600))
        var now = start
        var attempts: [TimeInterval] = []
        // The server is down for good: every attempt fails.
        while now < start.addingTimeInterval(2_000) {
            if let batch = policy.update(blocked, away: true, now: now) {
                attempts.append(now.timeIntervalSince(start))
                policy.failed(batch, now: now)
            }
            now.addTimeInterval(1)
        }
        let gaps = zip(attempts.dropFirst(), attempts).map { $0 - $1 }
        #expect(Array(gaps.prefix(5)) == [30, 60, 120, 240, 480])
        #expect(gaps.dropFirst(5).allSatisfy { $0 == 600 }, "capped at 10 minutes: \(gaps)")
        #expect(policy.pendingCount == 1, "the episode is still owed a push")
    }

    @Test func successAfterFailureDeliversAndClearsBackoff() throws {
        var policy = PushPolicy(settings: .init(grace: 0, sessionCooldown: 0, burst: 100, refillEvery: 1, retryAfter: 30))
        let step2 = policy.update(blocked, away: true, now: start)
        let first = try #require(step2)
        policy.failed(first, now: start)
        let step3 = policy.update(blocked, away: true, now: start.addingTimeInterval(29))
        #expect(step3 == nil)
        let step4 = policy.update(blocked, away: true, now: start.addingTimeInterval(30))
        let retry = try #require(step4)
        #expect(retry.items == first.items)
        policy.delivered(retry, now: start.addingTimeInterval(30))
        #expect(policy.nextRetry == nil)
        #expect(policy.pendingCount == 0)

        // A later episode goes out with no leftover delay.
        let other = [sessionView(.blocked, id: "s2")]
        let step5 = policy.update(other, away: true, now: start.addingTimeInterval(31))
        #expect(step5 != nil)
    }

    @Test func failureStillSpendsRateLimitTokens() throws {
        var policy = PushPolicy(settings: .init(grace: 0, burst: 2, refillEvery: 3600, retryAfter: 0))
        var attempts = 0
        for second in 0..<100 {
            if let batch = policy.update(blocked, away: true, now: start.addingTimeInterval(Double(second))) {
                attempts += 1
                policy.failed(batch, now: start.addingTimeInterval(Double(second)))
            }
        }
        #expect(attempts == 2, "a server that always fails gets the burst, not a request per second")
    }

    @Test func deliveryForAnEpisodeThatEndedDoesNotMarkTheNextOne() throws {
        var policy = PushPolicy(settings: .init(grace: 0, sessionCooldown: 0))
        let first = policy.update(blocked, away: true, now: start)
        let old = try #require(first)
        // While the request is out, the prompt is answered and a new one appears and goes out too.
        _ = policy.update([sessionView(.working)], away: true, now: start.addingTimeInterval(1))
        let second = policy.update(blocked, away: true, now: start.addingTimeInterval(2))
        let newer = try #require(second)
        // The first request finishes: it must not count for the new prompt.
        policy.delivered(old, now: start.addingTimeInterval(3))
        #expect(policy.pendingCount == 1, "the new prompt is still owed its own delivery")
        // If the new request then fails, the new prompt is retried, not forgotten.
        policy.failed(newer, now: start.addingTimeInterval(4))
        #expect(policy.pendingCount == 1)
    }

    @Test func failureForAnEpisodeThatEndedIsHarmless() throws {
        var policy = PushPolicy(settings: .init(grace: 0, retryAfter: 0))
        let step7 = policy.update(blocked, away: true, now: start)
        let old = try #require(step7)
        _ = policy.update([], away: true, now: start.addingTimeInterval(1))
        policy.failed(old, now: start.addingTimeInterval(2))
        #expect(policy.pendingCount == 0)
    }

    @Test func clockSetBackDoesNotSkipTheCooldown() throws {
        var policy = PushPolicy(settings: .init(grace: 0, sessionCooldown: 120))
        _ = policy.tick(blocked, away: true, now: start)
        _ = policy.tick([sessionView(.working)], away: true, now: start.addingTimeInterval(1))
        // The clock jumps back an hour and the session waits again.
        let back = start.addingTimeInterval(-3600)
        let step8 = policy.tick(blocked, away: true, now: back)
        #expect(step8.isEmpty, "cooldown restarts from the new time")
        let step9 = policy.tick(blocked, away: true, now: back.addingTimeInterval(119))
        #expect(step9.isEmpty)
        let step10 = policy.tick(blocked, away: true, now: back.addingTimeInterval(120))
        #expect(step10.count == 1, "and does not last an hour")
    }

    @Test func clockSetBackDoesNotStretchTheRetryWait() throws {
        var policy = PushPolicy(settings: .init(grace: 0, burst: 100, refillEvery: 1, retryAfter: 30, maxRetryAfter: 600))
        let step11 = policy.update(blocked, away: true, now: start)
        let batch = try #require(step11)
        policy.failed(batch, now: start)
        let back = start.addingTimeInterval(-86_400)
        let step12 = policy.update(blocked, away: true, now: back)
        #expect(step12 != nil, "a day-old retry time is not waited out")
    }

    @Test func resetClearsBackoff() throws {
        var policy = PushPolicy(settings: .init(grace: 0, retryAfter: 600))
        let step13 = policy.update(blocked, away: true, now: start)
        let batch = try #require(step13)
        policy.failed(batch, now: start)
        policy.reset()
        #expect(policy.nextRetry == nil)
    }
}

@Suite struct PushContentTests {
    private func item(_ state: LampState, _ name: String, waitingFor: String? = nil) -> PushItem {
        PushItem(sessionId: name, state: state, name: name, waitingFor: waitingFor)
    }

    @Test func singleBlockedWithoutNamesSaysOnlyThatSomethingWaits() {
        let content = PushContent.make(for: [item(.blocked, "Fix the Acme invoice bug", waitingFor: "permission prompt")], includeNames: false)
        #expect(content.title == "A Claude Code session is waiting for you")
        #expect(content.body == "Answer on your Mac.")
        #expect(!content.body.contains("Acme"))
        #expect(!content.title.contains("Acme"))
        #expect(content.priority == 4)
        #expect(content.tags == ["bulb"])
    }

    @Test func countsWithoutNames() {
        let content = PushContent.make(for: [item(.blocked, "a"), item(.blocked, "b"), item(.finished, "c")], includeNames: false)
        #expect(content.title == "2 Claude Code sessions are waiting for you")
        #expect(content.body == "2 waiting, 1 finished.\nAnswer on your Mac.")
    }

    @Test func finishedOnlyIsNormalPriority() {
        let one = PushContent.make(for: [item(.finished, "a")], includeNames: false)
        #expect(one.title == "A Claude Code session finished")
        #expect(one.priority == 3)
        let two = PushContent.make(for: [item(.finished, "a"), item(.finished, "b")], includeNames: false)
        #expect(two.title == "2 Claude Code sessions finished")
    }

    @Test func namesListedWithReasonsWhenAllowed() {
        let content = PushContent.make(
            for: [item(.blocked, "deploy", waitingFor: "permission prompt"), item(.blocked, "tests"), item(.finished, "docs")],
            includeNames: true
        )
        #expect(content.body == """
        deploy: waiting for permission prompt
        tests: waiting
        docs: finished
        Answer on your Mac.
        """)
    }

    @Test func longListIsCut() {
        let items = (1...9).map { item(.blocked, "s\($0)") }
        let lines = PushContent.make(for: items, includeNames: true).body.split(separator: "\n")
        #expect(lines.count == PushContent.maxListed + 2)
        #expect(lines[PushContent.maxListed] == "and 4 more")
    }

    @Test func folderPathsNeverAppearEvenWithNames() {
        let views = [sessionView(.blocked, id: "x", name: "", cwd: "/Users/someone/clients/acme-secret")]
        var policy = PushPolicy(settings: .init(grace: 0))
        let items = policy.tick(views, away: true, now: start)
        #expect(items.count == 1)
        let content = PushContent.make(for: items, includeNames: true)
        // displayName falls back to the folder's last component; that is a name, not a path.
        #expect(!content.body.contains("/Users"))
        #expect(!content.body.contains("clients"))
    }

    @Test func controlAndInvisibleCharactersAreStripped() {
        let sneaky = "safe\u{202E}txt.exe\nTitle: fake\r\u{0}\u{200B}\u{2028}end\u{7}"
        let cleaned = PushContent.clean(sneaky, limit: 200)
        #expect(cleaned == "safetxt.exeTitle: fakeend")
        let content = PushContent.make(for: [item(.blocked, sneaky)], includeNames: true)
        #expect(content.body.split(separator: "\n").count == 2, "a name cannot add lines")
    }

    @Test func whitespaceIsSqueezed() {
        #expect(PushContent.clean("  a \u{00A0}\u{3000}  b   ", limit: 100) == "a b")
        #expect(PushContent.clean("\t\t", limit: 100) == "")
    }

    @Test func longNamesAreTruncatedByCharacterNotByte() {
        let name = String(repeating: "👩‍💻", count: 100)
        let cleaned = PushContent.clean(name, limit: 10)
        #expect(cleaned.count == 10)
        #expect(cleaned.hasSuffix("…"))
        #expect(cleaned.hasPrefix("👩‍💻"), "grapheme clusters are not split")
        #expect(PushContent.clean("exactly10!", limit: 10) == "exactly10!")
        #expect(PushContent.clean("👩‍💻 fix", limit: 50) == "👩‍💻 fix", "joiners inside emoji survive")
    }

    @Test func emptyReasonFallsBackToPlainWaiting() {
        let content = PushContent.make(for: [item(.blocked, "x", waitingFor: "\u{200B} ")], includeNames: true)
        #expect(content.body.hasPrefix("x: waiting\n"))
    }
}

@Suite struct WakePolicyTests {
    @Test func workingKeepsAwakeIdleDoesNot() {
        var policy = WakePolicy()
        let awake1 = policy.shouldStayAwake([sessionView(.working)], now: start)
        #expect(awake1)
        let awake2 = policy.shouldStayAwake([sessionView(.idle)], now: start)
        #expect(!awake2)
        let awake3 = policy.shouldStayAwake([], now: start)
        #expect(!awake3)
    }

    @Test func waitingKeepsAwakeOnlyUpToTheCap() {
        var policy = WakePolicy(blockedFor: 1800)
        let blocked = [sessionView(.blocked)]
        let awake4 = policy.shouldStayAwake(blocked, now: start)
        #expect(awake4)
        let awake5 = policy.shouldStayAwake(blocked, now: start.addingTimeInterval(1799))
        #expect(awake5)
        let awake6 = policy.shouldStayAwake(blocked, now: start.addingTimeInterval(1800))
        #expect(!awake6, "a forgotten prompt does not hold the Mac all night")
        let awake7 = policy.shouldStayAwake(blocked, now: start.addingTimeInterval(86_400))
        #expect(!awake7)
    }

    @Test func finishedHasAShorterCap() {
        var policy = WakePolicy(blockedFor: 1800, finishedFor: 300)
        let finished = [sessionView(.finished)]
        let awake8 = policy.shouldStayAwake(finished, now: start)
        #expect(awake8)
        let awake9 = policy.shouldStayAwake(finished, now: start.addingTimeInterval(300))
        #expect(!awake9)
    }

    @Test func aNewPromptRestartsTheCap() {
        var policy = WakePolicy(blockedFor: 100)
        _ = policy.shouldStayAwake([sessionView(.blocked)], now: start)
        let expired = policy.shouldStayAwake([sessionView(.blocked)], now: start.addingTimeInterval(150))
        #expect(!expired)
        _ = policy.shouldStayAwake([sessionView(.working)], now: start.addingTimeInterval(151))
        let awake10 = policy.shouldStayAwake([sessionView(.blocked)], now: start.addingTimeInterval(2))
        #expect(awake10, "the next prompt gets its own window")
    }

    @Test func anyActiveSessionWins() {
        var policy = WakePolicy(blockedFor: 10)
        _ = policy.shouldStayAwake([sessionView(.blocked, id: "a")], now: start)
        let mixed = [sessionView(.blocked, id: "a"), sessionView(.working, id: "b")]
        let awake11 = policy.shouldStayAwake(mixed, now: start.addingTimeInterval(3600))
        #expect(awake11)
    }

    @Test func clockGoingBackDoesNotHoldForever() {
        var policy = WakePolicy(blockedFor: 100)
        _ = policy.shouldStayAwake([sessionView(.blocked)], now: start)
        let back = start.addingTimeInterval(-86_400)
        let awake12 = policy.shouldStayAwake([sessionView(.blocked)], now: back)
        #expect(awake12)
        let awake13 = policy.shouldStayAwake([sessionView(.blocked)], now: back.addingTimeInterval(100))
        #expect(!awake13, "the cap restarts at the new time, not a day later")
    }

    @Test func endedSessionsAreForgotten() {
        var policy = WakePolicy(blockedFor: 100)
        _ = policy.shouldStayAwake([sessionView(.blocked)], now: start)
        _ = policy.shouldStayAwake([], now: start.addingTimeInterval(1))
        let awake14 = policy.shouldStayAwake([sessionView(.blocked)], now: start.addingTimeInterval(500))
        #expect(awake14, "a returning ID starts fresh")
    }
}
