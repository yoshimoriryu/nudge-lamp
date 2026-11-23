# Backlog

Ideas that are not planned yet.

## Nudge Lamp on the iPhone

A companion iPhone app that shows the lamp itself, not only pushes: a Live Activity on the Lock Screen and in the Dynamic Island, plus a widget, with the same moods as the menu bar bulb.

Why it waits:

- Battery. A Live Activity that tracks session state needs frequent updates, and every update wakes the phone. Updates would have to be pushed only on mood changes, never polled.
- Cost and upkeep. It needs a paid Apple Developer account for APNs and Live Activity push tokens, a second app to sign and ship, and a relay or the Mac itself acting as the APNs provider.
- The `.p8` APNs key cannot ship inside a public Mac app, since anyone could extract it. Each user would need their own key, or a small relay would have to hold it.

Prior art to read first: Codync (SwiftUI iPhone app with a Live Activity and an APNs relay on Cloudflare Workers) and Happy (encrypted relay and Expo push).
