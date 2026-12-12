# Remote release and hands-free recording conflicts

## Reproduction

In build 501, hold the Xiaomi voice button for a long sentence and release it. If dictation still appears to be running, tap Voice once. With a closed lid the tap could unexpectedly activate an iPhone microphone and prevent the next companion session from starting.

The Bluetooth log recorded releases after 45.6 and 59.94 seconds. For the 45.6-second Codex hold, audio drained and the second shortcut was submitted. A shortcut receipt alone cannot establish the composer state. During two other real holds we observed the public Codex controls change from **Stop dictation** to **Finishing dictation** to **Dictate**. The intermittent failure to finish was not independently reproduced on those two holds.

The next short release was unconditionally treated as a request for hands-free capture. The closed-lid selector preferred a phone, even ahead of an available USB mic. The selected Core Audio transport was wireless Continuity. In one case its capture startup completed after the stop press. This explains why the stop attempt could take over a different input.

## Change

The RC003 handler buffers the beginning of a press before starting the target. Release or remote timeout ends a hold. A single tap cannot start dictation. Two completed short presses on the same device and target can open an eligible built-in or USB mic. Unknown and Continuity transports are excluded and capture requires the selected device UID. With no eligible mic the session ends without a shortcut. A stale capture callback cannot feed a new session.

The native Codex route checks only accessibility controls in the original window. It uses the named stop control and can retry the same still-active control once. Idle and finishing states are left alone. A single tap never sends a blind toggle. No editor contents are read.

## Verification

Run `swift test --disable-keychain --filter 'XiaomiVoiceGestureTests|VoiceFnTapSessionControllerTests|CoreVoiceInputJourneyTests|MacMicrophoneInputTests'`. Check a long hold, preservation of the first samples, a second press that becomes a hold, expired taps, target changes, missing inputs, and the distinction between task and dictation controls. Follow the [physical microphone checks](../Testing/CompanionControl.md) for actual text, external microphone behavior and companion handoff.
