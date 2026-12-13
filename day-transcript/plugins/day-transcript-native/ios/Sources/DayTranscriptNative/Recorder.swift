import Foundation
import AVFoundation
import Speech

/// Records meeting audio to an AAC file in the app sandbox while running
/// a live on-device transcription preview.
///
/// Design notes:
/// - AVAudioSession category .playAndRecord + the `audio` background mode
///   (Info.plist UIBackgroundModes) keep the engine running with the
///   phone locked, the same mechanism Voice Memos uses.
/// - Audio is written as 44.1kHz mono AAC at 64 kbps (about 29 MB per
///   hour, about 288 MB for a 10-hour day). The earlier 16kHz AAC
///   settings were rejected by AVAudioFile with error 560226676
///   (!fmt, unsupported format) on device, so do not lower the sample
///   rate back without testing file creation on a real iPhone.
/// - Silence handling: when the input stays below -45 dBFS for 2+
///   minutes and the current session is at least 2 minutes long, the
///   session is finalized and a new one starts automatically, so a
///   whole day separates into meetings on its own.
/// - Live transcription is a PREVIEW only. SFSpeech recognition tasks
///   are unreliable over long stretches, so the live task is rotated
///   every ~50 seconds and the text stitched. The stored transcript is
///   produced afterwards from the file by Transcriber, which is also
///   where speaker labels come from.
/// - A phone call or Siri interruption finalizes the current session
///   (audio is never lost); recording does not auto-resume afterwards.
final class Recorder {

    // MARK: Callbacks (set by the plugin)

    /// ~2x per second: level in dBFS, seconds of current silence, elapsed.
    var onLevel: ((_ db: Float, _ silenceSeconds: Double, _ elapsed: Double) -> Void)?
    /// Live preview text for the current session.
    var onLiveText: ((_ text: String) -> Void)?
    /// A session file was closed (stop, silence split, or interruption).
    /// The session arrives with status "transcribing".
    var onSessionEnded: ((_ session: Session) -> Void)?
    /// Recording was stopped by an audio interruption (call, Siri).
    var onInterruption: (() -> Void)?
    /// Recording had to stop because a new session could not be started
    /// (e.g. the recording file could not be created). Carries the real
    /// error text, never a guess.
    var onError: ((_ message: String) -> Void)?

    // MARK: Configuration

    static let silenceThresholdDb: Float = -45
    static let silenceSplitSeconds: Double = 120
    static let minSessionSeconds: Double = 120
    static let maxSessionSeconds: Double = 4 * 3600
    static let liveTaskRotationSeconds: Double = 50

    // MARK: State

    private let engine = AVAudioEngine()
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let stateQueue = DispatchQueue(label: "daytranscript.recorder.state")
    private var converter: AVAudioConverter?
    private var currentFile: AVAudioFile?
    private var currentSessionId: String?
    private var sessionStart: Date?
    private var lastVoiceAt: Date?
    private var latestDb: Float = -60
    private var meterTimer: DispatchSourceTimer?

    private var liveRequest: SFSpeechAudioBufferRecognitionRequest?
    private var liveTask: SFSpeechRecognitionTask?
    private var liveTaskStartedAt: Date?
    private var liveBaseText = ""
    private var livePartialText = ""

    private(set) var isRecording = false

    var activeSessionId: String? { currentSessionId }

    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleMediaReset),
            name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Public control

    /// Starts the engine and the first session. Returns the new session.
    func start() throws -> Session {
        guard !isRecording else {
            throw NSError(domain: "DayTranscript", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Already recording."])
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.allowBluetooth, .allowBluetoothA2DP])
        try session.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handleTap(buffer: buffer)
        }
        engine.prepare()
        try engine.start()
        isRecording = true
        startMeterTimer()
        do {
            return try beginSession()
        } catch {
            teardownEngine()
            throw error
        }
    }

    /// Stops the engine and finalizes the current session.
    func stop() {
        guard isRecording else { return }
        finalizeCurrentSession()
        teardownEngine()
    }

    // MARK: Session lifecycle

    /// Free space on the phone, for the start-recording error message so
    /// we stop guessing whether storage is the cause.
    static func freeSpaceDescription() -> String {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let free = attrs[.systemFreeSize] as? Int64 {
            return "\(free / 1024 / 1024) MB free"
        }
        return "free space unknown"
    }

    private func beginSession() throws -> Session {
        let id = UUID().uuidString
        let now = Date()
        let fm = FileManager.default
        // Build 5 swallowed the real failure here and guessed
        // "storage full?", so surface the actual reason instead.
        let recordings = SessionStore.recordingsDir
        if !fm.fileExists(atPath: recordings.path) {
            do {
                try fm.createDirectory(at: recordings, withIntermediateDirectories: true)
            } catch {
                throw NSError(domain: "DayTranscript", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Could not create the Recordings folder: \(error.localizedDescription)"])
            }
        }
        guard fm.isWritableFile(atPath: recordings.path) else {
            throw NSError(domain: "DayTranscript", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "The Recordings folder is not writable. Phone storage: \(Recorder.freeSpaceDescription())."])
        }
        let url = SessionStore.audioURL(for: id)
        // Known-valid AAC configuration. Build 7 used 16kHz mono AAC at
        // 64 kbps with an encoder quality key, and AVAudioFile rejected
        // it on device with 560226676 (!fmt). Keep the processing
        // format explicit so the converter output below matches
        // file.processingFormat exactly.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: url,
                                   settings: settings,
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        } catch {
            // One clean fallback at the other standard iPhone sample
            // rate, in case a future iOS version rejects 44.1kHz AAC
            // file creation. Same .m4a container and mono layout, so
            // transcription and diarization need no changes (both read
            // the sample rate from the file).
            var fallbackSettings = settings
            fallbackSettings[AVSampleRateKey] = 48000
            fallbackSettings[AVEncoderBitRateKey] = 96000
            do {
                file = try AVAudioFile(forWriting: url,
                                       settings: fallbackSettings,
                                       commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            } catch {
                let nsError = error as NSError
                throw NSError(domain: "DayTranscript", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Could not create the recording file (\(url.lastPathComponent)): \(error.localizedDescription) (code \(nsError.code)). Phone storage: \(Recorder.freeSpaceDescription())."])
            }
        }
        var session: Session?
        stateQueue.sync {
            currentSessionId = id
            sessionStart = now
            lastVoiceAt = now
            liveBaseText = ""
            livePartialText = ""
            currentFile = file
            let inputFormat = engine.inputNode.outputFormat(forBus: 0)
            converter = AVAudioConverter(from: inputFormat, to: file.processingFormat)
            converter?.primeMethod = .none
            session = Session(id: id,
                              startedAt: SessionStore.isoString(now),
                              endedAt: nil,
                              durationSec: 0,
                              audioFile: "\(id).m4a",
                              status: "recording",
                              statusNote: nil,
                              segments: [],
                              speakerNames: [:])
        }
        startLiveTask()
        return session!
    }

    /// Closes the current audio file and hands the session to the plugin
    /// for transcription. Does not stop the engine.
    private func finalizeCurrentSession() {
        var finished: Session?
        stateQueue.sync {
            guard let id = currentSessionId, let start = sessionStart else { return }
            let now = Date()
            finished = Session(id: id,
                               startedAt: SessionStore.isoString(start),
                               endedAt: SessionStore.isoString(now),
                               durationSec: now.timeIntervalSince(start),
                               audioFile: "\(id).m4a",
                               status: "transcribing",
                               statusNote: nil,
                               segments: [],
                               speakerNames: [:])
            currentFile = nil
            converter = nil
            currentSessionId = nil
            sessionStart = nil
        }
        stopLiveTask()
        if let finished = finished {
            SessionStore.save(finished)
            onSessionEnded?(finished)
        }
    }

    private func teardownEngine() {
        isRecording = false
        meterTimer?.cancel()
        meterTimer = nil
        stopLiveTask()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false,
                                                       options: [.notifyOthersOnDeactivation])
    }

    // MARK: Tap handling (metering, file write, live transcription feed)

    private func handleTap(buffer: AVAudioPCMBuffer) {
        // Metering from channel 0.
        if let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            let n = Int(buffer.frameLength)
            for i in 0..<n { sum += channel[i] * channel[i] }
            let rms = sqrt(sum / Float(n))
            let db = rms > 0 ? 20 * log10(rms) : -60
            stateQueue.async { [weak self] in
                guard let self = self else { return }
                self.latestDb = db
                if db >= Recorder.silenceThresholdDb {
                    self.lastVoiceAt = Date()
                }
            }
        }

        // Feed the live transcription request.
        liveRequest?.append(buffer)

        // Convert to the file processing format (44.1kHz mono) and append.
        stateQueue.async { [weak self] in
            guard let self = self,
                  let converter = self.converter,
                  let file = self.currentFile else { return }
            let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
            guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                             frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            if out.frameLength > 0 {
                try? file.write(from: out)
            }
        }
    }

    // MARK: Meter timer (level events + silence split)

    private func startMeterTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.isRecording else { return }
            var db: Float = -60
            var silence: Double = 0
            var elapsed: Double = 0
            var shouldSplit = false
            self.stateQueue.sync {
                db = self.latestDb
                if let start = self.sessionStart {
                    elapsed = Date().timeIntervalSince(start)
                }
                if let lastVoice = self.lastVoiceAt {
                    silence = Date().timeIntervalSince(lastVoice)
                }
                shouldSplit = self.currentSessionId != nil &&
                    ((silence >= Recorder.silenceSplitSeconds && elapsed >= Recorder.minSessionSeconds) ||
                     elapsed >= Recorder.maxSessionSeconds)
            }
            self.onLevel?(db, silence, elapsed)
            if shouldSplit {
                self.finalizeCurrentSession()
                if self.isRecording {
                    do {
                        _ = try self.beginSession()
                    } catch {
                        // The timer handler cannot throw, so stop the
                        // recording and surface the real reason instead
                        // of carrying on with no session file.
                        self.stop()
                        self.onError?("Recording stopped: could not start a new session after a quiet split: \(error.localizedDescription)")
                    }
                }
            }
            // Rotate the live recognition task before it goes stale.
            if let started = self.liveTaskStartedAt,
               Date().timeIntervalSince(started) >= Recorder.liveTaskRotationSeconds,
               self.isRecording {
                self.rotateLiveTask()
            }
        }
        timer.resume()
        meterTimer = timer
    }

    // MARK: Live transcription (preview only)

    private func startLiveTask() {
        guard let recognizer = speechRecognizer,
              recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }
        liveRequest = request
        liveTaskStartedAt = Date()
        liveTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self = self, let result = result else { return }
            self.livePartialText = result.bestTranscription.formattedString
            let combined = (self.liveBaseText + " " + self.livePartialText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self.onLiveText?(combined)
            if result.isFinal {
                self.liveBaseText = combined
                self.livePartialText = ""
            }
        }
    }

    private func rotateLiveTask() {
        // Keep whatever the current task had heard, then start fresh.
        let heard = (liveBaseText + " " + livePartialText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        liveBaseText = heard
        livePartialText = ""
        liveTask?.cancel()
        liveTask = nil
        liveRequest = nil
        if isRecording && currentSessionId != nil {
            startLiveTask()
        }
    }

    private func stopLiveTask() {
        liveRequest?.endAudio()
        liveTask?.cancel()
        liveTask = nil
        liveRequest = nil
        liveTaskStartedAt = nil
    }

    // MARK: Interruptions

    @objc private func handleInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began && isRecording {
            // A call or Siri took the microphone. Finalize what we have;
            // Blake restarts recording with one tap when he is ready.
            finalizeCurrentSession()
            teardownEngine()
            onInterruption?()
        }
    }

    @objc private func handleMediaReset() {
        if isRecording {
            finalizeCurrentSession()
            teardownEngine()
            onInterruption?()
        }
    }
}
