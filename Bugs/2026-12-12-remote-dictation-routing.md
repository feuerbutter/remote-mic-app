# A failed app stop disabled dictation routing on the remote

## Evidence from build 504

With simulated Fn taps enabled, the physical remote used Codex dictation and Gemini Speak to Window in WeChat. Eight WeChat submissions had a matching accessibility dismissal followed by an absent overlay. Later, the original Claude stop action returned false after playback drained. A second hold was already queued. The Mac logged `stop_tap_failed fallback=hardware_fn`, applied a non-neutralized mapping and saved the tap preference as off. The next 43 remote starts in the initial observation all used `hardware_mapping`. That path bypasses both app selection and Gemini result cleanup. The companion host still logged `source=phone route=codex`.

These observations establish the change in routing. The reason the original app rejected Stop and the exact content of the drafts are unknown.

## Reproduction and correction

Start one app, release, queue a second hold with buffered audio, then return failure for the first app's stop. Before the fix the session controller disabled itself and lost the pending hold. The bridge also kept the old control until a successful key-up.

The controller now resolves an app action after destination readiness and retains it through the matching stop. Session teardown releases that action even after a failure. Failed starts consume the rest of the current hold without playing it. Failed stops finish the old session and let the queued hold choose its own destination. Only failures on the literal Fn path request the existing hardware fallback. No startup migration changes an intentionally disabled preference.

## Verification

Run `swift test --disable-keychain --filter 'VoiceFnTapSessionControllerTests|XiaomiVoiceGestureTests|CoreVoiceInputJourneyTests|VoiceKeyModeTests|MacMicrophoneInputTests'`. The regression covers an unavailable stop with a queued hold, a failed start, an interruption during the opening tap and a return to literal Fn. Follow the [physical remote checks](../Testing/CompanionControl.md) for WeChat insertion, card disappearance and the first native Codex draft after switching apps.
