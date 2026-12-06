import XCTest
@testable import Spindle

/// Film on a DVD is encoded at an even 23.976 fps, not on the disc's 29.97 clock
/// (Plex on Apple TV plays the uneven timing with the audio late).
final class DVDFrameRateTests: XCTestCase {

    func testParsesFfmpegsLastProgressLine() {
        let output = "Input #0, mpeg...\nframe= 1000 fps=0.0 q=-1.0 size=N/A time=00:00:41.70 bitrate=N/A\r"
            + "frame=166717 fps=9000 q=-1.0 Lsize=N/A time=01:55:53.34 bitrate=N/A speed= 380x\n"
            + "video:4000000KiB audio:0KiB\n"
        let stats = DVDFrameRate.parseStats(output)
        XCTAssertEqual(stats?.frames, 166_717)
        XCTAssertEqual(stats?.seconds ?? 0, 6953.34, accuracy: 0.001)
        XCTAssertNil(DVDFrameRate.parseStats("No such file or directory"))
    }

    func testFilmVersusVideo() {
        XCTAssertTrue(DVDFrameRate.isFilm(frames: 166_717, seconds: 6953.34), "Speed: 23.976")
        XCTAssertTrue(DVDFrameRate.isFilm(frames: 163_000, seconds: 6953), "branching jumps lower the rate")
        XCTAssertFalse(DVDFrameRate.isFilm(frames: 208_400, seconds: 6953), "29.97 video")
        XCTAssertFalse(DVDFrameRate.isFilm(frames: 173_825, seconds: 6953), "PAL 25")
        XCTAssertFalse(DVDFrameRate.isFilm(frames: 100, seconds: 4), "too short to tell")
    }

    func testFilmTitlesGetAnEvenRate() {
        let ripper = MediaRipper()
        let title = DVDTitle(number: 1, vtsNumber: 1, vtsTitleNumber: 1, startSector: 0,
                             chapters: 1, angles: 1, duration: 600)
        let config = MediaRipper.RippingConfiguration(
            outputDirectory: "/tmp", selectedTitles: [], videoCodec: .h264, audioCodec: .aac,
            quality: .medium, includeSubtitles: true, includeChapters: true, mediaType: .dvd)
        let film = ripper.dvdEncodeArguments(for: title, input: "in.vob", output: "out.mkv",
                                             configuration: config, ffmpegPath: "/usr/bin/false", filmRate: true)
        XCTAssertTrue(film.joined(separator: " ").contains("-fps_mode cfr -r 24000/1001"))
        XCTAssertLessThan(film.firstIndex(of: "-r")!, film.firstIndex(of: "out.mkv")!)
        let video = ripper.dvdEncodeArguments(for: title, input: "in.vob", output: "out.mkv",
                                              configuration: config, ffmpegPath: "/usr/bin/false")
        XCTAssertFalse(video.contains("-r"))
    }

    /// Real ffmpeg, when installed: a 23.976 MPEG-2 stream is film, a 29.97 one isn't.
    func testProbeCountsPictures() throws {
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("ffmpeg not installed")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ rate: String) throws -> String {
            let path = dir.appendingPathComponent("\(rate.replacingOccurrences(of: "/", with: "_")).vob").path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpeg)
            process.arguments = ["-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=176x144:rate=\(rate)",
                                 "-t", "15", "-c:v", "mpeg2video", "-f", "vob", "-y", path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return path
        }
        XCTAssertTrue(DVDFrameRate.isFilm(input: try make("24000/1001"), ffmpegPath: ffmpeg))
        XCTAssertFalse(DVDFrameRate.isFilm(input: try make("30000/1001"), ffmpegPath: ffmpeg))
    }
}
