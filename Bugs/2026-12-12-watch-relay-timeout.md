# Watch dictation breaks when the phone is in the background

With the phone locked or in the background, the host accepted nonzero Watch audio, then saw no more packets. In two affected sessions the host drained everything it had received and reached its eight-second idle limit without a Stop report. These observations cannot distinguish a suspended phone from a missing Watch Connectivity delivery or reply.

In build 10 a missing Watch Connectivity reply ended capture and displayed a Mac error. The phone requested no extra background time for its active relay. Repeating the old unnumbered audio would risk playing it twice.

Build 11 requests a finite iOS background task while the Watch stream is active. A compatible phone acknowledges numbered delivery support at start. The Watch can send the same audio batch or final report up to three times, two seconds apart. The phone shares a pending result and remembers the last acknowledgement for this session. The Mac still receives the original ordered packets over one authenticated connection. A rejected operation is final. A missing phone reply points to the iPhone. Neither Start nor keyboard and navigation commands are repeated.

Run `swift test --disable-keychain --package-path CompanionControl` to check missing deliveries, lost and delayed replies, duplicate Stop, out-of-order and previous-session packets, and an unresponsive phone. The [device checks](../Testing/CompanionControl.md) cover locking the iPhone, lowering the wrist, final text and a second recording. Background time is granted by iOS and can expire. The app cannot guarantee continuous connectivity.

## Longer interruptions

The short retries in build 11 still failed on physical hardware. Two sessions stopped delivering audio about 16 seconds after Start. The Watch reported a missing phone reply. The screen state was unknown. An active phone process alone does not establish Watch Connectivity reachability.

Build 12 negotiates buffering across all three devices. The Watch keeps microphone capture separate from message acknowledgement. A single ordered sender retries the current batch until the bounded recovery deadline. The phone reauthenticates before a fresh packet after a gap exceeding five seconds. An ambiguous Mac response is never replayed. Only the same Watch session can reattach. Focus changes, a different virtual input and listener shutdown still abort it. The Mac accepts the backlog without forcing the Watch to wait for real-time playback on every packet. A normal Stop waits for the scheduled audio to drain. The 90-second capture cap stays in place. A missing phone, failed Mac or interrupted microphone can still end a recording.

The synthetic wrist-down test buffers 40 seconds and a two-byte tail through four missed attempts and compares the received bytes. It also checks idle expiry and the playback grace period. A timed device run and final text are separate acceptance checks.

## Missing Stop and busy state

A physical build 12 test resumed twice and delivered about 44 seconds of audio. The Mac had no remaining scheduled audio but never received a terminal report. It rejected another start until the idle deadline. These observations establish missing delivery. They do not identify the last failing hop or prove when the microphone stopped.

With build 13 on both mobile devices and the matching host, all three peers negotiate numbered delivery through to the Mac. The phone forwards a complete Watch batch in one authenticated request. The Mac splits it only after checking the session and sequence number, and remembers the most recent result through Stop. An ambiguous transport failure can now be retried without duplicate playback. The Watch shows captured seconds and has a confirmed cancel action while finishing. A cancelled session can be released by ID over a fresh connection. A missing or expired session returns a terminal error. Old builds use the prior protocol.

The tests intentionally lose the Mac reply to each batch and Stop, and compare every delivered byte and the number of submissions. Run the physical test separately to check the actual phone wakeup, elapsed capture time, complete text and immediate reuse.

## Overlapping microphone sessions

In a wrist-down test, the Mac resumed after a 36-second gap. It accepted and played all 816,000 frames captured at 16 kHz, then acknowledged Stop. The draft contained a repeated passage and another recording started. A prior Xiaomi tap had left hands-free Mac capture active. Both inputs could feed the same virtual microphone and both issued the same toggle shortcut. Matching frame counts establish audio delivery. They cannot establish a correct draft.

The combined Mac host now checks for an existing recording or unfinished stop before sending a companion shortcut. While a companion session is active, a competing remote start is blocked. Switching with Power finishes an existing released-key Xiaomi latch through its usual stop path. Holding the voice key retains its original behavior. A TLS test checks that both companion clients receive a busy result with no activity change when another input owns recording.
