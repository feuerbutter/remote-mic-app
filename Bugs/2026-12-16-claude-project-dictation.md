# Claude project dictation opened Gemini

## Evidence

On Mac build 506 an RC003 hold began with Claude Desktop in front. The Mac submitted the Gemini double Fn gesture and then single Fn on release. All 72,720 decoded samples played through the selected virtual input. No samples were dropped. About 0.95 seconds after submission SayAll pressed Cancel on the overlay. The overlay disappeared. The user saw a waveform and no text. The log cannot establish whether Gemini recognized speech, attempted a paste or was interrupted. Audio and transcript capture were off.

## Reproduction and correction

The project window exposed two enabled AXCheckBox controls titled `Dictate`. The old resolver returned the global fallback against that live window. Its exact start labels omitted `Dictate`. The selected control changed to `Stop dictation` and then `Finishing dictation…` before returning to idle.

Recognize the idle label, use the focused editor's geometry even if only the opposite pane has an idle button, and keep the Claude route when a control is unavailable. The existing application failure handling can now end that attempt without issuing a global shortcut. This applies to physical Fn taps and automatic companion routing. Explicit shortcuts, global mode choices, Gemini behavior in other apps and audio timing are unchanged.

## Verification

- Run `swift test --disable-keychain --package-path CompanionControl` for the label and two-pane regressions. Run `SAYALL_PRIVATE_PLATFORM_MODE=public swift test --disable-keychain` for Mac integration and hold, release, interruption and queued-session behavior.
- Exercised the revised Swift resolver and its start/stop actions against the same two-pane Claude window. With each empty pane focused in turn, a synthetic phrase played through the virtual input appeared in that pane. Both matched drafts were cleared without sending. This exercises native recognition and insertion. It does not simulate Bluetooth capture or establish what happened inside Gemini.
- For physical verification follow the Claude project case in [the test manual](../Testing/CompanionControl.md).
