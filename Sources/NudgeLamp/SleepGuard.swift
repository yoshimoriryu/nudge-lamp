import Foundation
import IOKit.pwr_mgt

/// Holds or releases one "prevent idle system sleep" assertion. Visible in `pmset -g assertions`.
final class SleepGuard {
    private var assertion: IOPMAssertionID = 0
    private(set) var holding = false

    func set(_ awake: Bool) {
        guard awake != holding else { return }
        if awake {
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Nudge Lamp: a Claude Code session is working or waiting, so it can still reach your phone" as CFString,
                &assertion
            )
            holding = status == kIOReturnSuccess
        } else {
            IOPMAssertionRelease(assertion)
            holding = false
        }
    }

    deinit {
        if holding { IOPMAssertionRelease(assertion) }
    }
}
