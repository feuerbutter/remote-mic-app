# SayAll Control

The local SayAll Mac build hosts its iPhone and Apple Watch companions under **Phone & Watch Remote** in the SayAll menu bar. The standalone **Control Mac** target also hosts the same remote for development. Swipe the center of the vertical strip to scroll the frontmost Mac window. Tap the top or bottom of the strip for Page Up or Page Down. Turning the Digital Crown also scrolls on Apple Watch, with four scroll units per Crown step.

Tap the overlapping-windows button to open a grid of the other running Mac apps. Tap an icon to activate its app. The grid labels each icon with the app name. Arrow keys use the focused Mac app’s bindings. ✓ sends Return, the delete icon sends Backspace, and **New line** sends Shift+Return in editors such as Codex. The Watch exposes these commands on screen.

## Build and pair

1. Build the local Mac app with the repository's local packaging entry point, then open `SayAllControl.xcodeproj` in Xcode. For physical devices, set your signing team on **Control Phone** and **Control Watch**, then run **Control Phone** on the paired iPhone. The iPhone bundle embeds the Watch app. You can also run **Control Watch** with the paired Watch as the Xcode destination for a development install. If your team needs unique bundle identifiers, update the Watch identifier and its `WKCompanionAppBundleIdentifier` together.
2. Tap the configured Xiaomi Power button once, or open **Phone & Watch Remote** in the SayAll menu bar and choose **Start remote**. Grant Accessibility to the running SayAll app if prompted.
3. Join the same local network. In SayAll Control on the iPhone, scan the Mac's QR code or paste the pairing code. Allow Local Network access when prompted. Upgrading from Mac build 496 requires one new scan because it kept the previous key only in memory. On an already paired phone use **Mac connection → Scan QR code**. The Mac can reveal the QR again with **Show pairing code**.
4. Open **SayAll Control** on Apple Watch. Its commands relay through the paired iPhone via Watch Connectivity. This requires a reachable iPhone with a valid Mac pairing.

The iPhone and Watch targets share the microphone artwork in the companion asset catalog. Xcode produces the icon sizes for each device. This fork uses its own microphone artwork on macOS as well. Legacy icon identifiers and resource names preserve saved preferences. The upstream logo license and notices refer to upstream artwork.

Minimum versions are macOS 14, iOS 17 and watchOS 10. For closed-lid use, keep the Mac awake in an active desktop session, such as clamshell mode with an external display.

## Menu bar status

Look at the small badge on the Mac’s SayAll icon. Hover over it or use VoiceOver for the reason.

| Badge | Meaning |
| --- | --- |
| Green ✓ | An iPhone or Watch has reached the Mac recently and the Mac is ready for dictation. The check also appears during a voice session. |
| Yellow − | Only the remote is connected, or a companion has reached the Mac but dictation needs attention. Check Accessibility, the sound input, the selected dictation app or an existing audio session. |
| Red × | No device is connected, the listener failed, or you stopped Phone & Watch Remote. Holding Power shows red even if Bluetooth stays connected. Tap Power to start again. |

SayAll Control **build 14** checks in about every 10 seconds while open on the iPhone or active on the Watch. The Watch uses the iPhone relay. These checks send no audio or button presses. After about 25 seconds without contact, the Mac drops the idle green check. Older clients refresh it only on discovery or use. A saved pairing alone cannot turn it green.

Green indicates Mac readiness. It cannot confirm microphone permission on the mobile device, reachability of both devices at once, or whether a particular editor will accept text. The existing yellow and red time warnings on the whole icon take priority during long Xiaomi recordings.

## Xiaomi Power button

The local combined build provides **Start Phone & Watch** and **Stop Phone & Watch** in the system and media action group. Assign them to Power single click and long press respectively for the intended remote. The two actions do not repeat. Existing double-click actions and gesture timings remain configurable.

| Gesture | Result |
| --- | --- |
| Tap once | Starts the Mac listener and selects SayAll as the macOS sound input when ready. Another tap keeps the pairing and active listener. |
| Hold until the long-press threshold (normally 550 ms) | Closes the listener and all active remote connections, including live dictation. Restores the prior input if SayAll is still selected. If the device is gone, the Mac prefers its built-in mic. A different input selected by hand is left alone. |
| Double-click with **Focus Input Field** assigned | Focuses the foreground app’s editor. When SayAll is in front this quietly does nothing. With this mapping the single click waits for the double-click interval (normally 300 ms) after release. |

Power finishes a hands-free Xiaomi session before switching companion control. An actively held microphone button keeps its normal behavior. The Mac rejects a second dictation while an input is active or finishing. Let the first one finish before switching.

Both devices keep the pairing in their local Keychains. Treat the QR and code like a password. **Stop remote** or quitting SayAll closes connections and restores a Power-managed input. **Reset pairing** invalidates the old credential and requires a fresh scan. **Forget Mac** clears only the iPhone’s copy. Starting from the menu alone leaves your sound input unchanged.

With the iPhone app in front, the phone discovers the saved Mac over Bonjour and sends an authenticated check when it appears. A checkmark means the Mac answered. Controls connect on demand, and live audio keeps its own connection. Apple Watch uses its paired iPhone. Power cannot launch sleeping or force-quit apps on other devices. Open SayAll Control on the phone if the Watch cannot reach the relay. Guest Wi-Fi that isolates clients can prevent discovery.

## Dictation

For wrist-down dictation, build the Mac host from this branch and use **build 13 or later on both mobile devices**. Open the iPhone app once after installing. Start on the Watch and wait for the stop button. You can lower your wrist. Raise it and tap Stop before 90 seconds. Keep the same Mac app focused until the draft appears. The counter beside **Recording on Watch** measures microphone audio captured on the Watch. The Mac waveform may pause when the phone is unavailable. Stop ends microphone capture immediately.

### After you tap Stop on the Watch

**Captured** shows how many seconds the Watch recorded. **Mac received** counts only audio batches acknowledged by the Mac. Both use the same 16 kHz audio and display tenths of a second. If you captured 32.0 s and the Mac received 24.5 s, 7.5 s still await confirmation. An older connection without Mac acknowledgements shows a dash instead of a count.

While the Watch says **Sending audio…**, it is still waiting for one or more batches. A small tail can be pending even when the rounded times match. **Finishing on Mac…** means all the audio is acknowledged and the Watch is waiting for the Mac to finish. Playback can take as long as the buffered speech. **Keep the original Mac app in front and check its draft.** Only the dictation app can show whether the words appeared.

If the iPhone stops responding, open **SayAll Control on iPhone** and leave the Watch transfer running. A Mac connection warning means the phone answered but could not reach the Mac. Check the Mac listener and network. To abandon the pending dictation, tap **Cancel** and confirm. Cancellation needs a connection to reach the Mac.

Only the active session can use its in-memory audio. The Mac acknowledges the numbered batches and Stop. A retry after a lost phone or Mac reply reuses that acknowledgement. The host checks the number of captured samples before it submits a completed Watch recording. No recordings are written to disk. iOS grants limited background time and watchOS can suspend live messages. The relay can reopen the authenticated Mac connection after a gap. A prolonged interruption, loss of the target or a microphone interruption still ends the session. If the Watch asks for the phone, reopen SayAll Control on the iPhone. For a Mac error check the listener and local network. Mixed builds fall back to shorter retries or the original single attempt.

Power selects **SayAll** automatically. For a manual start, select **SayAll** (or the compatible **BlackHole 2ch**) as the Mac sound input. Place the caret in the target app and leave that app focused. Use the microphone button on the iPhone or Watch to start, speak when the button becomes a stop button, then tap again to finish. The iPhone keeps one authenticated connection to the Mac for the dictation session. The iPhone selects its built-in microphone. The Watch records through a user-started audio session that continues when the display dims. It batches audio when the paired iPhone is slow to reply and relays the samples in order. Tap Stop to finish. A session lasts up to 90 seconds. The Mac reports an empty microphone signal if every delivered sample was zero. Capture diagnostics record levels, frame counts and the input type. Under **Dictation**, **Automatic** prefers the foreground app's composer dictation in Codex, Antigravity and Claude Desktop when available. Antigravity uses Control-M and Claude uses its focused composer’s **Dictate** button. With two project panes, click the intended input first. If its control is unavailable, ambiguous or still finishing, automatic dictation stops there without opening Gemini. Wait for **Dictate** to return and try again. This also applies to the physical remote with Fn taps enabled. The draft stays in the composer for you to review. Use the system default or the same SayAll virtual microphone in the target app's microphone picker. Other apps can use Gemini Speak to Window or macOS Dictation. The picker can select a global route explicitly. Gemini uses double Fn to start and single Fn to submit. **Codex global** requires the configured ⌃⇧D shortcut. **macOS Dictation** requires enabling Dictation and choosing **Start Dictation** for the Fn key in Keyboard settings. SayAll marks its own generated shortcuts so its microphone shortcut monitor ignores them. The Mac dictation app supplies recognition and text insertion. It may have its own network and privacy settings.

The iPhone also offers **On-device dictation** in the microphone button’s long-press menu. This sends only recognized text and is a separate mode. A Watch audio session needs a reachable paired iPhone. A change in Mac app focus or audio input ends the live session. Only a compatible Watch session can resume after losing its connection.

### Xiaomi RC003 Voice button

On a Mac with the saved hands-free setting enabled, choose **Buttons → Voice Button → Fn → Use Fn Taps for Voice Typing**. If an older build switched it off, turn it on once. Quitting preserves this choice. Explicit per-app shortcuts take precedence.

| Gesture | Result |
| --- | --- |
| Hold Voice | Speak into the remote. SayAll buffers the first 320 ms while it recognizes the hold. Release to finish after the audio tail plays. |
| Tap Voice once | Stops hands-free recording. In Codex it can also stop a recording still visible in the composer. An idle tap starts nothing. |
| Double-tap Voice | Make two short taps with at most 400 ms between them. Speak into a local Mac or USB microphone. Tap once to stop. |

Hands-free uses the selected eligible microphone, then the built-in mic with the lid open, then a USB mic. With the lid closed, connect a USB mic or hold Voice to use the remote. A double-tap cannot select Continuity, Bluetooth or virtual inputs. Use SayAll Control on the phone or Watch to start recording on that device.

The physical remote starts Codex dictation with ⌘⇧D. On release or a recovery tap, SayAll looks for an enabled **Stop dictation** button in the original window. With one editor in front it sends ⌘⇧D. When a question and the main composer are both open, it clicks the recording editor’s verified stop button and restores the pointer. Keep that button visible. An idle **Dictate** button in the other editor cannot hide the recording.

SayAll checks once more after 550 ms and retries only if the same control still shows recording. If you change windows, SayAll can request a stop through the original button without sending a shortcut to your new window. Wait for the editable draft while Codex finishes. An integrated iPhone or Watch dictation session keeps the virtual microphone active until playback completes or the session ends.

Each hold uses the app selected when its dictation starts. With Gemini Speak to Window in WeChat, release Voice and let Gemini paste the text. SayAll then closes the floating result card. After switching to Codex, the next hold uses Codex dictation. If another app loses its dictation control, SayAll keeps app routing enabled and preserves the beginning of a hold already waiting for playback.

If an older build switched the remote to plain Fn after an app error, select **Fn** and re-enable **Use Fn Taps for Voice Typing** in the voice button settings. Updating preserves an intentionally disabled setting. The iPhone and Watch use the separate **Dictation** picker.

## Mac signing for local updates

Use the same certificate-backed signing identity and bundle identifier for successive local Mac builds. An ad-hoc Xcode build uses a code requirement tied to a specific binary, which can invalidate a previously granted Accessibility permission after an update. The menu shows whether the running host actually has permission.

## Verification

Run `swift test --disable-keychain --package-path CompanionControl` from the repository root for wire-format and local TLS tests. Follow the [device and app test matrix](../Testing/CompanionControl.md) for build and runtime checks. See the [product scope](../feature/companion-control/PRODUCT_SPEC.md) for connection and insertion behavior.
