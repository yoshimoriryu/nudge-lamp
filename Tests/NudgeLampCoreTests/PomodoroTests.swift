import Foundation
import Testing
@testable import NudgeLampCore

@Suite struct PomodoroTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func stoppedByDefault() {
        let timer = Pomodoro()
        #expect(!timer.isRunning)
        #expect(timer.remaining(now: start) == nil)
    }

    @Test func focusRunsTwentyFiveMinutes() {
        var timer = Pomodoro()
        timer.start(.focus, now: start)
        #expect(timer.phase == .focus)
        #expect(abs((timer.remaining(now: start) ?? 0) - 25 * 60) < 0.001)
        #expect(timer.tick(now: start.addingTimeInterval(25 * 60 - 1)) == nil)
        #expect(timer.isRunning)
        #expect(timer.tick(now: start.addingTimeInterval(25 * 60)) == .focus)
        #expect(!timer.isRunning)
    }

    @Test func endsOnlyOnce() {
        var timer = Pomodoro()
        timer.start(.rest, now: start)
        #expect(timer.tick(now: start.addingTimeInterval(3600)) == .rest)
        #expect(timer.tick(now: start.addingTimeInterval(3601)) == nil)
    }

    @Test func remainingNeverNegative() {
        var timer = Pomodoro()
        timer.start(.rest, now: start)
        #expect(timer.remaining(now: start.addingTimeInterval(10 * 60)) == 0)
    }

    @Test func stopCancels() {
        var timer = Pomodoro()
        timer.start(.focus, now: start)
        timer.stop()
        #expect(timer.tick(now: start.addingTimeInterval(3600)) == nil)
    }

    @Test func restartingReplacesPhase() {
        var timer = Pomodoro()
        timer.start(.focus, now: start)
        timer.start(.rest, now: start.addingTimeInterval(60))
        #expect(timer.phase == .rest)
        #expect(abs((timer.remaining(now: start.addingTimeInterval(60)) ?? 0) - 5 * 60) < 0.001)
    }

    @Test func labels() {
        #expect(Pomodoro.shortLabel(25 * 60) == "25m")
        #expect(Pomodoro.shortLabel(25 * 60 + 0.0001) == "25m")
        #expect(Pomodoro.shortLabel(24 * 60 + 1) == "25m")
        #expect(Pomodoro.shortLabel(30) == "1m")
        #expect(Pomodoro.shortLabel(0) == "1m")
        #expect(Pomodoro.clockLabel(25 * 60) == "25:00")
        #expect(Pomodoro.clockLabel(61.5) == "1:02")
        #expect(Pomodoro.clockLabel(0) == "0:00")
    }
}
