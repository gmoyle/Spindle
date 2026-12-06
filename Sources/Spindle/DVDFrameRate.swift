import Foundation

/// Film on an NTSC DVD is 24 fps ("soft telecine"): 23.976 pictures a second,
/// flagged to play on a 29.97 fps clock. Passed through as is, a rip keeps that
/// clock: frames last 1/30 s or 1/15 s in an uneven pattern and the header says
/// 29.97. Plex on Apple TV plays such files with the audio late, so film titles
/// are encoded at an even 23.976 fps instead. The frames are the same; only
/// their timing changes.
enum DVDFrameRate {

    /// The output rate for film.
    static let film = "24000/1001"

    /// Pictures a second that count as film. Below 23.976 allows for the
    /// timestamp jumps of seamless branching; up to 24.5 for a film with a
    /// little 29.97 video in it. Video DVDs run 29.97, PAL 25.
    static let filmRange = 23.0...24.5

    static func isFilm(frames: Int, seconds: Double) -> Bool {
        guard frames > 0, seconds >= 10 else { return false }
        return filmRange.contains(Double(frames) / seconds)
    }

    /// The last `frame=` count and `time=` of ffmpeg's progress output.
    static func parseStats(_ output: String) -> (frames: Int, seconds: Double)? {
        let lines = output.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        for line in lines.reversed() {
            guard let frame = capture(#"frame=\s*(\d+)"#, in: line).flatMap({ Int($0) }),
                  let time = capture(#"time=(-?\d+):(\d+):(\d+(?:\.\d+)?)"#, in: line, groups: 3) else { continue }
            let parts = time.split(separator: ":").compactMap { Double($0) }
            guard parts.count == 3 else { continue }
            return (frame, parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        return nil
    }

    /// Counts the main video stream's pictures by copying it to nowhere (no
    /// decoding: a few seconds for a whole film on local disk). False when
    /// ffmpeg can't tell.
    static func isFilm(input: String, ffmpegPath: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = ["-nostdin", "-hide_banner", "-probesize", "200M", "-analyzeduration", "120M",
                             "-i", input, "-map", "0:v:0", "-c", "copy", "-f", "null", "-"]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        // Read to EOF before waiting, or a full pipe blocks ffmpeg.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(bytes: data, encoding: .utf8),
              let stats = parseStats(text) else { return false }
        let film = isFilm(frames: stats.frames, seconds: stats.seconds)
        let rate = Double(stats.frames) / max(stats.seconds, 1)
        Logger.shared.log(String(format: "%@: %d frames in %.0f s (%.3f fps) → %@",
                                 (input as NSString).lastPathComponent, stats.frames, stats.seconds,
                                 rate, film ? "film, even 23.976 fps" : "as is"),
                          category: .dvdRipping)
        return film
    }

    private static func capture(_ pattern: String, in text: String, groups: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let parts = (1...groups).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        return parts.count == groups ? parts.joined(separator: ":") : nil
    }
}
