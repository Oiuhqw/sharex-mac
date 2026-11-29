import Foundation

/// SubRip captions made from the markers of a recording. A video player that finds the file next to the video
/// shows each marker at the time the agent added it.
public enum SessionCaptions {
    public static let fileName = "capture.srt"
    private static let cueMilliseconds = 5000

    /// - Parameters:
    ///   - startedAt: The time of the first video frame.
    ///   - videoSeconds: The length of the video.
    /// - Returns: nil when no marker with text falls inside the video.
    public static func subRip(markers: [SessionMarker], startedAt: Date, videoSeconds: Double) -> String? {
        guard videoSeconds.isFinite, videoSeconds > 0 else { return nil }
        let end = Int((videoSeconds * 1000).rounded(.down))
        // A marker that arrived before the first frame shows at the start of the video.
        let notes = markers.enumerated().compactMap { index, marker -> (at: Int, order: Int, text: String)? in
            let offset = marker.timestamp.timeIntervalSince(startedAt) * 1000
            guard offset.isFinite, offset < Double(end), let text = text(of: marker) else { return nil }
            return (Int(max(0, offset).rounded()), index, text)
        }.sorted { ($0.at, $0.order) < ($1.at, $1.order) }
        guard !notes.isEmpty else { return nil }
        var cues: [String] = []
        for (index, note) in notes.enumerated() {
            // Markers at the same time share the screen. A later marker replaces this one.
            let next = notes[(index + 1)...].first { $0.at > note.at }?.at ?? end
            let until = min(note.at + cueMilliseconds, next, end)
            cues.append("\(index + 1)\n\(timestamp(note.at)) --> \(timestamp(until))\n\(note.text)\n")
        }
        return cues.joined(separator: "\n")
    }

    /// A blank line ends a SubRip cue and an arrow starts a time line, so the label keeps neither.
    private static func text(of marker: SessionMarker) -> String? {
        let lines = marker.label.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-->", with: "->") }
            .filter { !$0.isEmpty }
        let parts = [lines.joined(separator: "\n"), marker.outcome.map { "[\($0.rawValue)]" } ?? ""].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func timestamp(_ milliseconds: Int) -> String {
        String(format: "%02d:%02d:%02d,%03d", milliseconds / 3_600_000, milliseconds / 60_000 % 60,
               milliseconds / 1000 % 60, milliseconds % 1000)
    }
}
