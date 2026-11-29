import Darwin
import Foundation
import Testing
@testable import NudgeLampCore

/// The tty goes into AppleScript source between quotes, so only plain device paths may pass.
@Suite struct TTYPathTests {
    @Test(arguments: ["/dev/ttys003", "/dev/ttys000", "/dev/ttyp1", "/dev/ttyUSB0"])
    func plainDevicePathsPass(path: String) {
        #expect(ProcessLookup.isPlainTTYPath(path))
    }

    @Test(arguments: [
        "",
        "/dev/tty",
        "/dev/ttys003\"",
        "/dev/ttys003\" then do shell script \"id\" --",
        "/dev/ttys\\003",
        "/dev/ttys 003",
        "/dev/ttys003\n",
        "/dev/../dev/ttys003",
        "/dev/console",
        "ttys003",
        "/dev/ttyś003",
        "/dev/tty" + String(repeating: "s", count: 40),
    ])
    func anythingElseIsRefused(path: String) {
        #expect(!ProcessLookup.isPlainTTYPath(path))
    }

    @Test func ownTerminalPassesWhenThereIsOne() {
        // Under `swift test` in a terminal this is a real tty; under CI there may be none.
        guard let tty = ProcessLookup.tty(of: getpid()) else { return }
        #expect(ProcessLookup.isPlainTTYPath(tty))
    }
}
