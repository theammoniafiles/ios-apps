import Foundation
import Speech
import AVFoundation

/// On-device transcription of a finished recording.
///
/// Uses SFSpeechRecognizer with `requiresOnDeviceRecognition = true`.
/// If the device/locale cannot do on-device recognition, transcription
/// fails honestly (status "failed") instead of silently sending audio
/// to Apple's servers — the app's privacy rule forbids that.
///
/// The file is fed to the recognizer in ~50 second windows because
/// SFSpeechAudioBufferRecognitionRequest tasks are not reliable over
/// long stretches of audio. Segment timestamps are offset back to
/// session time.
enum Transcriber {

    enum TranscribeError: LocalizedError {
        case onDeviceUnavailable
        case recognizerUnavailable
        case audioUnreadable
        case recognitionFailed(String)

        var errorDescription: String? {
            switch self {
            case .onDeviceUnavailable:
                return "This iPhone cannot do on-device speech recognition for this language, and Day Transcript never sends audio to a server. The recording is saved; transcription is not available for it."
            case .recognizerUnavailable:
                return "Speech recognition is not available right now. The recording is saved."
            case .audioUnreadable:
                return "The recording file could not be read back."
            case .recognitionFailed(let detail):
                return "Recognition failed: \(detail)"
            }
        }
    }

    private static let windowSeconds = 50.0

    /// Transcribes the whole file. Completion fires on an arbitrary
    /// queue with speaker-labeled segments.
    static func transcribe(fileURL: URL,
                           completion: @escaping (Result<[TranscriptSegment], Error>) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            completion(.failure(TranscribeError.recognizerUnavailable))
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            completion(.failure(TranscribeError.onDeviceUnavailable))
            return
        }
        guard let file = try? AVAudioFile(forReading: fileURL) else {
            completion(.failure(TranscribeError.audioUnreadable))
            return
        }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = file.length
        guard totalFrames > 0 else {
            completion(.success([]))
            return
        }

        let windowFrames = AVAudioFramePosition(windowSeconds * sampleRate)
        var allSegments: [TranscriptSegment] = []
        let queue = DispatchQueue(label: "daytranscript.transcriber")

        func transcribeWindow(at offset: AVAudioFramePosition) {
            if offset >= totalFrames {
                // All windows done: run diarization over the segments.
                let spans = allSegments.map { Diarizer.SegmentSpan(start: $0.start, end: $0.end) }
                let speakers = Diarizer.assignSpeakers(fileURL: fileURL, spans: spans)
                for i in allSegments.indices {
                    allSegments[i].speaker = i < speakers.count ? speakers[i] : 0
                }
                completion(.success(allSegments))
                return
            }
            let framesHere = min(windowFrames, totalFrames - offset)
            file.framePosition = offset
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                                frameCapacity: AVAudioFrameCount(framesHere)) else {
                completion(.failure(TranscribeError.audioUnreadable))
                return
            }
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(framesHere))
            } catch {
                completion(.failure(TranscribeError.audioUnreadable))
                return
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = false
            request.requiresOnDeviceRecognition = true
            if #available(iOS 16.0, *) {
                request.addsPunctuation = true
            }
            request.append(buffer)
            request.endAudio()

            var finished = false
            recognizer.recognitionTask(with: request) { result, error in
                queue.async {
                    guard !finished else { return }
                    if let error = error {
                        finished = true
                        completion(.failure(TranscribeError.recognitionFailed(error.localizedDescription)))
                        return
                    }
                    guard let result = result, result.isFinal else { return }
                    finished = true
                    let windowStart = Double(offset) / sampleRate
                    for seg in result.bestTranscription.segments {
                        let text = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        allSegments.append(TranscriptSegment(
                            start: windowStart + seg.timestamp,
                            end: windowStart + seg.timestamp + seg.duration,
                            speaker: 0,
                            text: text))
                    }
                    transcribeWindow(at: offset + framesHere)
                }
            }
        }

        queue.async { transcribeWindow(at: 0) }
    }
}
