import XCTest
@testable import Spindle

/// Feature-length TV episodes (Columbo: two ~95-minute episodes plus their
/// 3¼-hour "play all") — classification, episode selection, season
/// identification from TMDB-style episode runtimes, and the advisory series
/// label probe's effect on routing.
final class FeatureLengthSeasonTests: XCTestCase {

    // MARK: - Classification

    private func minutes(_ m: [Double]) -> [Int] { m.map { Int($0 * 60) } }

    /// The disc that motivated this: 1:38:54 + 1:34:59 episodes, their
    /// 3:13:52 "play all" join, and three sub-30-second titles.
    private let columboSeconds = [5934, 5699, 11632, 25, 14, 9]

    func testColumboDiscClassifiesAsTVSeason() {
        let result = ContentTypeClassifier.classify(titleDurationsSeconds: columboSeconds)
        XCTAssertEqual(result.type, .tvShow)
        XCTAssertGreaterThanOrEqual(result.confidence, ContentRouter.autoRouteConfidenceThreshold)
    }

    func testPlayAllJoinFindsTheColumboJoin() {
        let join = ContentTypeClassifier.playAllJoin(titleDurationsSeconds: columboSeconds)
        XCTAssertEqual(join?.partMinutes.count, 2, "the two episodes")
        XCTAssertEqual(join?.joinedMinutes ?? 0, 193.87, accuracy: 0.01)
        XCTAssertLessThanOrEqual(join?.matchError ?? 1, 0.001, "the join is frame-exact")
    }

    func testSitcomSeasonStillClassifiesAndSkipsItsPlayAll() {
        // Dr. Katz-shaped: six ~22-minute episodes, a 2:14 join, junk.
        let durations = [1335, 1334, 1345, 1341, 1381, 1298, 8058, 49, 67, 62]
        let result = ContentTypeClassifier.classify(titleDurationsSeconds: durations)
        XCTAssertEqual(result.type, .tvShow)
        XCTAssertGreaterThanOrEqual(result.confidence, ContentRouter.autoRouteConfidenceThreshold)
        let selection = TVEpisodeSelection.select(durationsSeconds: durations.map(Double.init))
        XCTAssertEqual(selection?.episodes.sorted(), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(selection?.playAll, [6])
    }

    func testThreeFeatureLengthEpisodesClassifyAsTV() {
        // No play-all this time: three ~95-minute episodes sit in the widened
        // episode band, above the old 65-minute ceiling.
        let result = ContentTypeClassifier.classify(titleDurationsSeconds: minutes([95, 96, 94, 0.3, 0.2]))
        XCTAssertEqual(result.type, .tvShow)
    }

    func testTwoFeatureEpisodesWithoutPlayAllStillReadAsMovie() {
        // Without a join there isn't enough structure to say TV on durations
        // alone — the label probe and the review queue handle these.
        let result = ContentTypeClassifier.classify(titleDurationsSeconds: minutes([98.9, 95.0]))
        XCTAssertEqual(result.type, .movie)
        XCTAssertLessThan(result.confidence, ContentRouter.autoRouteConfidenceThreshold)
    }

    func testMovieWithLongExtrasStaysMovie() {
        // A 118-minute feature with 30-minute extras: the extras are too short
        // to form a play-all join and too few to cluster.
        let result = ContentTypeClassifier.classify(titleDurationsSeconds: minutes([118, 30, 12, 4]))
        XCTAssertEqual(result.type, .movie)
    }

    // MARK: - Episode selection

    func testColumboEpisodesSelectedPlayAllSkipped() {
        let selection = TVEpisodeSelection.select(durationsSeconds: columboSeconds.map(Double.init))
        XCTAssertEqual(selection?.episodes, [0, 1], "the two episodes")
        XCTAssertEqual(selection?.playAll, [2], "their join")
        XCTAssertEqual(selection?.extras, [], "junk under five minutes is not an extra")
    }

    func testAdvisorySelectionAcceptsTwoSimilarTitlesOnly() {
        let advisory = TVEpisodeSelection.selectAdvisory(durationsSeconds: minutes([98.9, 95.0]).map(Double.init))
        XCTAssertEqual(advisory?.episodes, [0, 1])
        XCTAssertNil(TVEpisodeSelection.selectAdvisory(durationsSeconds: minutes([98.9]).map(Double.init)),
                     "a lone feature is not episodic, even advisorially")
    }

    // MARK: - Season identification by episode runtimes

    /// TMDB-style: several seasons with an episode runtime each (OMDb-style
    /// providers pass nil runtimes and can't be matched).
    private struct RuntimeProvider: TVMetadataProvider {
        let name = "Fake"
        /// season → runtimes of episodes 1, 2, 3…; nil = unknown.
        let runtimesBySeason: [Int: [Int?]]

        func searchSeries(query: String, completion: @escaping ([SeriesMatch]) -> Void) {
            completion([SeriesMatch(id: "873", name: "Columbo", year: "1971", provider: "Fake")])
        }

        func season(_ number: Int, of series: SeriesMatch, completion: @escaping (SeasonListing?) -> Void) {
            guard let runtimes = runtimesBySeason[number] else { completion(nil); return }
            let episodes = runtimes.enumerated().map { offset, runtime in
                SeasonListing.Episode(number: offset + 1, title: "S\(number)E\(offset + 1)", runtimeMinutes: runtime)
            }
            completion(SeasonListing(season: number, seasonCount: runtimesBySeason.keys.count, episodes: episodes))
        }
    }

    private var temp: URL!
    private var originalTVRoot: String!
    private var memory: TVSeriesMemory!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("runtimematch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        originalTVRoot = SettingsManager.shared.tvShowsRootDirectory
        SettingsManager.shared.tvShowsRootDirectory = temp.appendingPathComponent("TV").path
        memory = TVSeriesMemory(fileURL: temp.appendingPathComponent("memory.json"))
    }

    override func tearDownWithError() throws {
        SettingsManager.shared.tvShowsRootDirectory = originalTVRoot
        try? FileManager.default.removeItem(at: temp)
    }

    /// A rip folder of episode files with the given durations.
    private func rip(_ name: String, episodes: [Double]) throws -> (String, [RippedTitle]) {
        let folder = temp.appendingPathComponent(name).path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: folder + "/disc_info.json"))
        var titles: [RippedTitle] = []
        for (index, duration) in episodes.enumerated() {
            let path = folder + String(format: "/Title %02d.mkv", index + 1)
            try Data("video \(index)".utf8).write(to: URL(fileURLWithPath: path))
            titles.append(RippedTitle(path: path, durationSeconds: duration, isEpisode: true))
        }
        return (folder, titles)
    }

    private func file(_ folder: String, titles: [RippedTitle],
                      provider: TVMetadataProvider) -> TVLibraryFiler.Outcome {
        TVLibraryFiler.file(folderPath: folder, discName: "COLUMBO", discIdentity: "COLUMBO#id", titles: titles,
                            provider: provider, memory: memory)
    }

    func testRuntimeIdentifiesSeasonAndEpisodes() throws {
        // Season 3's episodes 3–4 (99 and 95 minutes) match the disc's episodes.
        let provider = RuntimeProvider(runtimesBySeason: [
            1: [75, 75, 75, 75, 75, 75],
            2: [90, 90, 90, 90, 90, 90],
            3: [80, 76, 99, 95, 120, 130],
        ])
        let (folder, titles) = try rip("COLUMBO", episodes: [5934, 5699])
        guard case .filed(let summary, let seasonFolder) = file(folder, titles: titles, provider: provider)
        else { return XCTFail("should be filed") }
        XCTAssertTrue(summary.contains("S03E03"), summary)
        let names = try FileManager.default.contentsOfDirectory(atPath: seasonFolder).sorted()
        XCTAssertEqual(names, ["Columbo (1971) - S03E03 - S3E3.mkv", "Columbo (1971) - S03E04 - S3E4.mkv"])
        // The identified numbers are remembered, so the show's next disc continues from them.
        XCTAssertEqual(memory.show(forKey: "columbo")?.discs.first?.firstEpisode, 3)
    }

    func testPALSpeedupStillMatches() throws {
        // A PAL disc runs ~4% fast: its durations are shorter than the listed
        // runtimes but inside the tolerance.
        let provider = RuntimeProvider(runtimesBySeason: [
            1: [75, 75, 75, 75, 75, 75],
            2: [90, 90, 90, 90, 90, 90],
            3: [80, 76, 99, 95, 120, 130],
        ])
        let (folder, titles) = try rip("COLUMBO_PAL", episodes: [5934 * 0.96, 5699 * 0.96])
        guard case .filed(let summary, _) = file(folder, titles: titles, provider: provider)
        else { return XCTFail("PAL durations should still match") }
        XCTAssertTrue(summary.contains("S03E03"), summary)
    }

    func testAmbiguousSeasonsWaitForReview() throws {
        // Two seasons match about equally well (above the frame-close
        // early-exit), so which one this disc is needs a human.
        let runtimes: [Int: [Int?]] = [
            1: [75, 75, 75, 75, 75, 75],
            2: [96, 90, 103, 91, 120, 130],
            3: [96, 90, 103, 91, 120, 130],
        ]
        let (folder, titles) = try rip("COLUMBO_AMBIGUOUS", episodes: [5934, 5699])
        guard case .unsure(let reason) = file(folder, titles: titles,
                                              provider: RuntimeProvider(runtimesBySeason: runtimes))
        else { return XCTFail("should be unsure") }
        XCTAssertTrue(reason.contains("Several seasons"), reason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: titles[0].path), "nothing moves when unsure")
    }

    func testMissingRuntimesFallBackToTheSeasonGuess() throws {
        // OMDb lists no runtimes, so identification can't run: the disc waits
        // for review as before.
        let provider = RuntimeProvider(runtimesBySeason: [
            1: [nil, nil, nil, nil, nil, nil],
            2: [nil, nil, nil, nil, nil, nil],
            3: [nil, nil, nil, nil, nil, nil],
        ])
        let (folder, titles) = try rip("COLUMBO_OMDB", episodes: [5934, 5699])
        guard case .unsure(let reason) = file(folder, titles: titles, provider: provider)
        else { return XCTFail("should be unsure") }
        XCTAssertTrue(reason.contains("3 seasons"), reason)
    }

    // MARK: - The label probe's advisory effect on routing

    func testSeriesHintPresetsTheReviewGuessToTV() {
        let routing = (SettingsManager.shared.contentRoutingEnabled, SettingsManager.shared.autoRouteHighConfidence)
        SettingsManager.shared.contentRoutingEnabled = true
        SettingsManager.shared.autoRouteHighConfidence = true
        defer {
            SettingsManager.shared.contentRoutingEnabled = routing.0
            SettingsManager.shared.autoRouteHighConfidence = routing.1
        }
        let titles = [RippedTitle(path: "/tmp/e1.mkv", durationSeconds: 5934, isEpisode: true),
                      RippedTitle(path: "/tmp/e2.mkv", durationSeconds: 5699, isEpisode: true)]

        // With the hint: two ~95-minute episodes classify as a movie on
        // durations alone, but the review's pre-set says TV.
        let hinted = PendingRoutingQueue(defaults: UserDefaults(suiteName: "hint-\(UUID().uuidString)")!)
        _ = ContentRouter.handleCompletedRip(
            folderPath: "/tmp/COLUMBO", discName: "COLUMBO", titleDurationsSeconds: [5934, 5699],
            rippedTitles: titles, seriesHint: true, queue: hinted,
            tvFiler: { _, _, _, _, _ in .unsure("not asked") })
        XCTAssertEqual(hinted.items.first?.guessedType, .tvShow, "the review's guess says TV")

        // Without it: the same disc waits with the structure's own guess.
        let plain = PendingRoutingQueue(defaults: UserDefaults(suiteName: "plain-\(UUID().uuidString)")!)
        _ = ContentRouter.handleCompletedRip(
            folderPath: "/tmp/COLUMBO", discName: "COLUMBO", titleDurationsSeconds: [5934, 5699],
            rippedTitles: titles, queue: plain, tvFiler: { _, _, _, _, _ in .unsure("not asked") })
        XCTAssertEqual(plain.items.first?.guessedType, .movie, "no hint: the classifier's own guess stands")
    }
}
