import Foundation
import Capacitor
import AVFoundation
import Speech
import UIKit

/// Day Transcript native bridge.
///
/// Privacy contract: this plugin contains no networking code at all.
/// Audio and transcripts live in the app sandbox. The only way anything
/// leaves the phone is `shareSession`, which presents the iOS share
/// sheet for a text file and only runs when Blake taps Export.
@objc(DayTranscriptPlugin)
public class DayTranscriptPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "DayTranscriptPlugin"
    public let jsName = "DayTranscript"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "checkPermissions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestPermissions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "startRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopRecording", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listSessions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "renameSpeaker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "mergeSpeaker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "deleteSession", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "shareSession", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getStorageInfo", returnType: CAPPluginReturnPromise)
    ]

    private let recorder = Recorder()
    private let workQueue = DispatchQueue(label: "daytranscript.plugin", qos: .userInitiated)

    override public func load() {
        recorder.onLevel = { [weak self] db, silence, elapsed in
            self?.notifyListeners("level", data: [
                "db": db,
                "silenceSeconds": silence,
                "elapsedSeconds": elapsed,
                "sessionId": self?.recorder.activeSessionId ?? ""
            ])
        }
        recorder.onLiveText = { [weak self] text in
            self?.notifyListeners("liveTranscript", data: [
                "text": text,
                "sessionId": self?.recorder.activeSessionId ?? ""
            ])
        }
        recorder.onSessionEnded = { [weak self] session in
            self?.notifyListeners("sessionEnded", data: ["session": session.asDictionary])
            self?.transcribe(session: session)
        }
        recorder.onInterruption = { [weak self] in
            self?.notifyListeners("interrupted", data: [:])
        }
        recorder.onError = { [weak self] message in
            self?.notifyListeners("recordingError", data: ["message": message])
        }
        recoverInterruptedSessions()
    }

    // MARK: Permissions

    private func permissionStates() -> [String: String] {
        let mic: String
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: mic = "granted"
        case .denied: mic = "denied"
        default: mic = "prompt"
        }
        let speech: String
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speech = "granted"
        case .denied, .restricted: speech = "denied"
        default: speech = "prompt"
        }
        return ["microphone": mic, "speech": speech]
    }

    @objc public override func checkPermissions(_ call: CAPPluginCall) {
        call.resolve(permissionStates())
    }

    @objc public override func requestPermissions(_ call: CAPPluginCall) {
        AVAudioSession.sharedInstance().requestRecordPermission { _ in
            SFSpeechRecognizer.requestAuthorization { _ in
                call.resolve(self.permissionStates())
            }
        }
    }

    // MARK: Recording control

    @objc func startRecording(_ call: CAPPluginCall) {
        let states = permissionStates()
        guard states["microphone"] == "granted", states["speech"] == "granted" else {
            call.reject("Microphone and speech recognition permission are required. States: \(states)")
            return
        }
        do {
            let session = try recorder.start()
            SessionStore.save(session)
            call.resolve(["session": session.asDictionary])
        } catch {
            call.reject("Could not start recording: \(error.localizedDescription)")
        }
    }

    @objc func stopRecording(_ call: CAPPluginCall) {
        recorder.stop()
        call.resolve(["recording": false])
    }

    @objc func getState(_ call: CAPPluginCall) {
        call.resolve([
            "recording": recorder.isRecording,
            "sessionId": recorder.activeSessionId ?? ""
        ])
    }

    // MARK: Sessions

    @objc func listSessions(_ call: CAPPluginCall) {
        workQueue.async {
            let sessions = SessionStore.loadAll().map { $0.asDictionary }
            call.resolve(["sessions": sessions])
        }
    }

    @objc func renameSpeaker(_ call: CAPPluginCall) {
        guard let id = call.getString("sessionId"),
              let speaker = call.getInt("speaker"),
              let name = call.getString("name"),
              var session = SessionStore.load(id: id) else {
            call.reject("Session or parameters not found.")
            return
        }
        session.speakerNames[String(speaker)] = name
        SessionStore.save(session)
        call.resolve(["session": session.asDictionary])
    }

    @objc func mergeSpeaker(_ call: CAPPluginCall) {
        guard let id = call.getString("sessionId"),
              let from = call.getInt("from"),
              let to = call.getInt("to"),
              var session = SessionStore.load(id: id) else {
            call.reject("Session or parameters not found.")
            return
        }
        for i in session.segments.indices where session.segments[i].speaker == from {
            session.segments[i].speaker = to
        }
        session.speakerNames.removeValue(forKey: String(from))
        SessionStore.save(session)
        call.resolve(["session": session.asDictionary])
    }

    @objc func deleteSession(_ call: CAPPluginCall) {
        guard let id = call.getString("sessionId") else {
            call.reject("Missing sessionId.")
            return
        }
        if recorder.activeSessionId == id {
            call.reject("That session is still recording.")
            return
        }
        SessionStore.delete(id: id)
        call.resolve()
    }

    @objc func getStorageInfo(_ call: CAPPluginCall) {
        call.resolve(["bytes": SessionStore.totalBytes()])
    }

    // MARK: Share (the only way data leaves the phone, and only on tap)

    @objc func shareSession(_ call: CAPPluginCall) {
        guard let id = call.getString("sessionId"),
              let session = SessionStore.load(id: id) else {
            call.reject("Session not found.")
            return
        }
        let text = DayTranscriptPlugin.formatTranscript(session: session)
        let fileName = "day-transcript-\(id.prefix(8)).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            call.reject("Could not write the export file.")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let vc = self?.bridge?.viewController else {
                call.reject("No view controller to present the share sheet from.")
                return
            }
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let popover = activity.popoverPresentationController {
                popover.sourceView = vc.view
                popover.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY,
                                            width: 0, height: 0)
            }
            vc.present(activity, animated: true) {
                call.resolve()
            }
        }
    }

    /// Plain-text transcript with speaker names and clock times, grouped
    /// into turns (consecutive segments by the same speaker are joined).
    static func formatTranscript(session: Session) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let start = iso.date(from: session.startedAt) ?? Date()
        let clock = DateFormatter()
        clock.dateFormat = "h:mm a"
        let day = DateFormatter()
        day.dateFormat = "EEEE, MMMM d, yyyy"

        var lines: [String] = []
        lines.append("Day Transcript — \(day.string(from: start))")
        lines.append("Session \(clock.string(from: start))" +
                     (session.endedAt != nil ? " to \(clock.string(from: iso.date(from: session.endedAt!) ?? start))" : ""))
        lines.append("Transcribed on this iPhone. Speaker labels are automatic voice groupings and can be wrong.")
        lines.append("")

        var currentSpeaker: Int? = nil
        var currentTime = ""
        var currentText: [String] = []
        func flush() {
            guard let speaker = currentSpeaker, !currentText.isEmpty else { return }
            let name = session.speakerNames[String(speaker)] ?? "Speaker \(speaker + 1)"
            lines.append("[\(currentTime)] \(name): \(currentText.joined(separator: " "))")
            currentText = []
        }
        for seg in session.segments {
            if seg.speaker != currentSpeaker {
                flush()
                currentSpeaker = seg.speaker
                currentTime = clock.string(from: start.addingTimeInterval(seg.start))
            }
            currentText.append(seg.text)
        }
        flush()
        return lines.joined(separator: "\n")
    }

    // MARK: Transcription orchestration

    private func transcribe(session: Session) {
        let url = SessionStore.audioURL(for: session.id)
        Transcriber.transcribe(fileURL: url) { [weak self] result in
            guard var updated = SessionStore.load(id: session.id) else { return }
            switch result {
            case .success(let segments):
                updated.segments = segments
                updated.status = "ready"
                updated.statusNote = nil
                // Default display names for every speaker cluster found.
                var names = updated.speakerNames
                for seg in segments where seg.speaker >= 0 {
                    let key = String(seg.speaker)
                    if names[key] == nil { names[key] = "Speaker \(seg.speaker + 1)" }
                }
                updated.speakerNames = names
                if let file = try? AVAudioFile(forReading: url), file.length > 0 {
                    updated.durationSec = Double(file.length) / file.processingFormat.sampleRate
                }
            case .failure(let error):
                updated.status = "failed"
                updated.statusNote = error.localizedDescription
            }
            SessionStore.save(updated)
            self?.notifyListeners("transcriptionUpdate", data: ["session": updated.asDictionary])
        }
    }

    /// If the app was killed mid-recording or mid-transcription, the
    /// session JSON is left in a non-final state. Re-run transcription
    /// for those on launch so no audio is ever stranded.
    private func recoverInterruptedSessions() {
        workQueue.async { [weak self] in
            for session in SessionStore.loadAll()
            where session.status == "recording" || session.status == "transcribing" {
                var s = session
                s.status = "transcribing"
                SessionStore.save(s)
                self?.transcribe(session: s)
            }
        }
    }
}
