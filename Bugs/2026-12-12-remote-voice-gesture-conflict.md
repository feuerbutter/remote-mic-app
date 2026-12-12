# Remote release and hands-free recording conflicts

## Reproduction

In build 501, hold the Xiaomi voice button for a long sentence and release it. If dictation still appears to be running, tap Voice once. With a closed lid the tap could unexpectedly activate an iPhone microphone and prevent the next companion session from starting.

The Bluetooth log recorded releases after 45.6 and 59.94 seconds. For the 45.6-second Codex hold, audio drained and the second shortcut was submitted. A shortcut receipt alone cannot establish the composer state. During two other real holds we observed the public Codex controls change from **Stop dictation** to **Finishing dictation** to **Dictate**. The intermittent failure to finish was not independently reproduced on those two holds.

The next short release was unconditionally treated as a request for hands-free capture. The closed-lid selector preferred a phone, even ahead of an available USB mic. The selected Core Audio transport was wireless Continuity. In one case its capture startup completed after the stop press. This explains why the stop attempt could take over a different input.

## Change

The RC003 handler buffers the beginning of a press before starting the target. Release or remote timeout ends a hold. A single tap cannot start dictation. Two completed short presses on the same device and target can open an eligible built-in or USB mic. Unknown and Continuity transports are excluded and capture requires the selected device UID. With no eligible mic the session ends without a shortcut. A stale capture callback cannot feed a new session.

In build 502 a 54-second hold reproduced the stuck recording. Accessibility reported successful presses of **Stop dictation**, yet the same control stayed visible for about 18 seconds. Follow-up taps did leave the phone alone. There were also 15,360 samples waiting at release. The 750 ms deadline interrupted the last 3,120 samples.

Build 503 closed a 59.9-second main-composer hold automatically and played all 957,360 decoded samples. A six-second hold in a question exposed a separate problem. The main editor’s idle **Dictate** button appeared before **Stop dictation** in the question. The first match skipped the stop, and a second hold could start a recording in the main editor.

The native Codex route now ranks recording above finishing and idle in the original window. With one editor, it uses the enabled **Stop dictation** control to confirm recording before sending ⌘⇧D. With both editors present, it checks the exact button at its center point before clicking it and restoring the pointer. It can retry the same still-active control once. A background window can only receive a direct accessibility press. Idle, finishing and unrecognized states receive no stop shortcut. No editor contents are read. The Fn playback drain now allows up to 1.75 seconds and still completes as soon as playback ends, ahead of the independent two-second missing-callback deadline.

## Verification

Run `swift test --disable-keychain --filter 'XiaomiVoiceGestureTests|VoiceFnTapSessionControllerTests|CoreVoiceInputJourneyTests|MacMicrophoneInputTests'`. Check a long hold, preservation of the first samples, a second press that becomes a hold, expired taps, target changes, missing inputs, and the distinction between task and dictation controls. Follow the [physical microphone checks](../Testing/CompanionControl.md) for actual text, external microphone behavior and companion handoff.
