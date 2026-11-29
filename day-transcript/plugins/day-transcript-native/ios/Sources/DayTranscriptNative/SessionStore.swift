import Foundation

/// One transcribed chunk of speech inside a session.
/// `start`/`end` are seconds from the start of the session's audio file.
struct TranscriptSegment: Codable {
    var start: Double
    var end: Double
    /// Cluster index assigned by the Diarizer (0-based). -1 = unknown.
    var speaker: Int
    var text: String
}

/// A single recording session (one meeting, or one chunk of an all-day run
/// after an automatic silence split). Persisted as JSON in
/// Documents/Sessions/<id>.json; the audio lives in
/// Documents/Recordings/<id>.m4a. Nothing ever leaves the app sandbox
/// except through the explicit Share sheet.
struct Session: Codable {
    var id: String
    /// ISO-8601 start time (wall clock).
    var startedAt: String
    /// ISO-8601 end time (wall clock); nil while recording.
    var endedAt: String?
    var durationSec: Double
    var audioFile: String
    /// "recording" | "transcribing" | "ready" | "failed"
    var status: String
    /// Human-readable reason when status == "failed".
    var statusNote: String?
    var segments: [TranscriptSegment]
    /// Speaker cluster index (as string) -> display name, e.g. "0": "Speaker 1".
    /// Blake can rename these; the mapping is per session.
    var speakerNames: [String: String]

    var asDictionary: [String: Any] {
        var d: [String: Any] = [
            "id": id,
            "startedAt": startedAt,
            "durationSec": durationSec,
            "audioFile": audioFile,
            "status": status,
            "speakerNames": speakerNames,
            "segments": segments.map { seg in
                [
                    "start": seg.start,
                    "end": seg.end,
                    "speaker": seg.speaker,
                    "text": seg.text
                ] as [String: Any]
            }
        ]
        if let endedAt = endedAt { d["endedAt"] = endedAt }
        if let statusNote = statusNote { d["statusNote"] = statusNote }
        return d
    }
}

enum SessionStore {
    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var sessionsDir: URL {
        let url = documentsURL.appendingPathComponent("Sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var recordingsDir: URL {
        let url = documentsURL.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func audioURL(for sessionId: String) -> URL {
        recordingsDir.appendingPathComponent("\(sessionId).m4a")
    }

    static func sessionURL(for sessionId: String) -> URL {
        sessionsDir.appendingPathComponent("\(sessionId).json")
    }

    static func save(_ session: Session) {
        let url = sessionURL(for: session.id)
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: url, options: [.atomic])
        }
    }

    static func load(id: String) -> Session? {
        let url = sessionURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    static func loadAll() -> [Session] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil)) ?? []
        var sessions: [Session] = []
        for url in urls where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let session = try? JSONDecoder().decode(Session.self, from: data) {
                sessions.append(session)
            }
        }
        // Newest first.
        return sessions.sorted { $0.startedAt > $1.startedAt }
    }

    static func delete(id: String) {
        try? FileManager.default.removeItem(at: sessionURL(for: id))
        try? FileManager.default.removeItem(at: audioURL(for: id))
    }

    static func totalBytes() -> Int64 {
        var total: Int64 = 0
        for dir in [sessionsDir, recordingsDir] {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for url in urls {
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}
