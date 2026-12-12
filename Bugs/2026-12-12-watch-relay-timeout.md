# Watch dictation breaks when the phone is in the background

With the phone locked or in the background, the host accepted nonzero Watch audio, then saw no more packets. In two affected sessions the host drained everything it had received and reached its eight-second idle limit without a Stop report. These observations cannot distinguish a suspended phone from a missing Watch Connectivity delivery or reply.

In build 10 a missing Watch Connectivity reply ended capture and displayed a Mac error. The phone requested no extra background time for its active relay. Repeating the old unnumbered audio would risk playing it twice.

Build 11 requests a finite iOS background task while the Watch stream is active. A compatible phone acknowledges numbered delivery support at start. The Watch can send the same audio batch or final report up to three times, two seconds apart. The phone shares a pending result and remembers the last acknowledgement for this session. The Mac still receives the original ordered packets over one authenticated connection. A rejected operation is final. A missing phone reply points to the iPhone. Neither Start nor keyboard and navigation commands are repeated.

Run `swift test --disable-keychain --package-path CompanionControl` to check missing deliveries, lost and delayed replies, duplicate Stop, out-of-order and previous-session packets, and an unresponsive phone. The [device checks](../Testing/CompanionControl.md) cover locking the iPhone, lowering the wrist, final text and a second recording. Background time is granted by iOS and can expire. The app cannot guarantee continuous connectivity.

## Longer interruptions

The short retries in build 11 still failed on physical hardware. Two sessions stopped delivering audio about 16 seconds after Start. The Watch reported a missing phone reply. The screen state was unknown. An active phone process alone does not establish Watch Connectivity reachability.

Build 12 negotiates buffering across all three devices. The Watch keeps microphone capture separate from message acknowledgement. A single ordered sender retries the current batch until the bounded recovery deadline. The phone reauthenticates before a fresh packet after a gap exceeding five seconds. An ambiguous Mac response is never replayed. Only the same Watch session can reattach. Focus changes, a different virtual input and listener shutdown still abort it. The Mac accepts the backlog without forcing the Watch to wait for real-time playback on every packet. A normal Stop waits for the scheduled audio to drain. The 90-second capture cap stays in place. A missing phone, failed Mac or interrupted microphone can still end a recording.

The synthetic wrist-down test buffers 40 seconds and a two-byte tail through four missed attempts and compares the received bytes. It also checks idle expiry and the playback grace period. A timed device run and final text are separate acceptance checks.
