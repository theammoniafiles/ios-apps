# Day Transcript

Blake's personal all-day meeting recorder for iPhone. Bundle ID
`com.theammoniafiles.daytranscript`, Capacitor 7.6.10, iOS deployment
target 15.0 (this app only; it uses an iOS 15 AVAudioFile API).

## Privacy contract (non-negotiable)

Everything stays on the phone. The native plugin contains **no
networking code at all**: no uploads, no cloud transcription, no
analytics, no sync. Recordings (`Documents/Recordings/*.m4a`) and
transcripts (`Documents/Sessions/*.json`) live in the app sandbox.
The only way anything leaves the device is `shareSession`, which
presents the iOS share sheet for a text transcript and runs only when
Blake taps Share. Transcription is Apple's **on-device** speech
recognition with `requiresOnDeviceRecognition = true`; if a device or
language cannot do on-device recognition, the session is marked
"failed" with the reason instead of falling back to a server.

## How it works

- **Recording** (`Recorder.swift`): AVAudioEngine, AVAudioSession
  `.playAndRecord` + `UIBackgroundModes: audio`, so a session keeps
  recording with the phone locked. Audio is converted live to 44.1kHz
  mono AAC (44.1kHz, 64 kbps, about 288 MB for a 10-hour day). Input level is
  metered from the engine tap.
- **Auto-split**: input below -45 dBFS for 2 minutes (and the session
  is at least 2 minutes long) finalizes the session and starts a new
  one, so an all-day run separates into meetings by itself. Sessions
  also split at 4 hours for file-size safety.
- **Interruptions**: a phone call or Siri finalizes the current
  session (nothing is lost) and stops; Blake taps Start to resume.
  If the app is killed mid-recording, the session is recovered and
  transcribed on next launch.
- **Live preview**: while recording, an on-device recognition task
  shows rough live text. The task is rotated every ~50 seconds
  because long recognition tasks go stale. Preview only.
- **Final transcription** (`Transcriber.swift`): when a session ends,
  the file is re-transcribed in ~50-second windows with
  SFSpeechRecognizer (on-device enforced, punctuation on iOS 16+),
  giving clean segments with timestamps.
- **Speaker labels** (`Diarizer.swift`): iOS has no public on-device
  diarization API, so v1 uses voice-feature clustering: per segment,
  pitch (autocorrelation), pitch spread, spectral centroid/bandwidth
  (vDSP FFT), band-energy ratios, zero-crossing rate and energy are
  extracted from the audio, z-normalized, and clustered (greedy
  cosine-distance, max 6 speakers). Labels are "Speaker 1", "Speaker
  2", etc. Blake can rename speakers per session and merge a speaker
  that got split; both rewrite the stored session.
- **UI** (`www/index.html`): Record screen (start/stop, live level
  meter, quiet-timer, live preview, today's sessions), Day Log
  (grouped by day, full-text search across every transcript), Session
  screen (speaker turns with clock times, rename/merge speakers,
  Share, Delete). In a plain browser it runs in a clearly labeled
  preview mode with sample data.

## Native plugin

`plugins/day-transcript-native/` is a local Capacitor plugin
(npm `file:` dependency, linked as the `DayTranscriptNative` pod).
Swift sources:

- `DayTranscriptPlugin.swift` — bridge, permissions, session CRUD,
  share sheet, transcription orchestration, crash recovery.
- `Recorder.swift` — engine, file writing, metering, silence split,
  live transcription.
- `Transcriber.swift` — chunked on-device file transcription.
- `Diarizer.swift` — voice features + clustering.
- `SessionStore.swift` — Codable session model + sandbox storage.

JS talks to it via `Capacitor.registerPlugin('DayTranscript')`.

## Honest limits (v1)

- **Speaker labels are groupings, not truth.** Clearly different
  voices separate well; two similar voices can merge into one label,
  and one person can split into two (rename/merge fixes both).
- **Battery**: the mic, engine and live recognition running all day
  is a real drain. Expect to charge during the day; the final
  transcription of a long day also takes a while and runs best on
  power. Turning the live preview off is the first v2 lever if drain
  is too much.
- **Transcription accuracy** depends on mic distance and room noise;
  a phone across a conference table will miss quiet speakers.
  On-device recognition is a notch below Apple's server recognition,
  which this app refuses to use by design.
- **iOS background rules**: recording continues while locked because
  of the audio background mode, but iOS can still kill the app under
  extreme memory pressure; recovery on next launch covers that.
  Bluetooth headset mics work (`.allowBluetooth`); quality varies.
- English (US) only in v1. iOS-only; no Android build.

## Build

Codemagic workflow `day-transcript` in `../codemagic.yaml` mirrors
`finance-reset-board` (npm ci, cap sync, pod install, shared signing,
build-ipa). Build 5 (1.0 build 5) is in TestFlight and VALID, and it
fixed the Preview-mode latch: the real app loads on device. But
tapping Start Recording on build 5 failed with "Could not create the
recording file (storage full?)" because `beginSession()` swallowed
the real `AVAudioFile` error with `try?` and guessed. Build 6
surfaces the actual file-creation error (reason, error code, and the
phone's free space) in the alert, verifies the Recordings folder
exists and is writable first, and throws a real error instead of
returning nil. Build number 6.
`ITSAppUsesNonExemptEncryption=false` is set in Info.plist.

Local prep verified Nov 29, 2026: `npm install` clean, `npx cap sync
ios` detects the plugin and writes the pod + `packageClassList`,
JS/plist/JSON validated. Swift has not been compiled yet (no Mac in
this VM); the first Codemagic run is the first real compile, same as
every other app in this repo.

Build 8 (Dec 13, 2026) fixes recording file creation: build 7 on
device failed with AVAudioFile error 560226676 (!fmt) for its 16kHz
mono AAC settings. Build 8 writes 44.1kHz mono AAC at 64 kbps with
an explicit Float32 non-interleaved processing format, with one
48kHz/96 kbps AAC fallback. Transcriber and Diarizer read the sample
rate from the file, so they need no format change.
