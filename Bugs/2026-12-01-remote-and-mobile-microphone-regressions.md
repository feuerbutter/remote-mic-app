# Microphone routing and silent recordings

The combined host originally omitted the RC003 tap and hold routes. It could decode a voice stream while sending a plain Fn event to an app that required a shortcut. The host now applies the saved dictation route throughout the gesture. Verify the shortcut and the text in the target editor separately.

An earlier iPhone capture path produced all-zero samples even when the transport reported success. The phone now selects the built-in input and captures through AVCaptureSession. The Mac rejects a silent recording. Diagnostics contain aggregate levels, counts and stop reasons. The audio and transcript stay out of diagnostic messages.

Run `swift test --disable-keychain --package-path CompanionControl` for resampling, silence, delayed packets, and lossless compression. Follow the [device tests](../Testing/CompanionControl.md) for microphone access, target selection and text insertion.
