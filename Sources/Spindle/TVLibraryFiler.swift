import Foundation

/// Remembers, per show, which series it is and which episodes each disc held,
/// so disc 2 continues where disc 1 ended and every disc of a show files under
/// the same series. Stored as JSON in Application Support.
final class TVSeriesMemory {

    struct Show: Codable, Equatable {
        var series: SeriesMatch
        var discs: [TVEpisodePlanner.DiscRecord]
    }

    static let shared = TVSeriesMemory(fileURL: TestingUtilities.shared.isRunningInTestEnvironment
        ? FileManager.default.temporaryDirectory.appendingPathComponent("spindle-tv-series-\(UUID().uuidString).json")
        : AppIdentity.supportDirectory.appendingPathComponent("tv-series.json"))

    private let fileURL: URL
    private let lock = NSLock()
    private var shows: [String: Show]

    init(fileURL: URL) {
        self.fileURL = fileURL
        shows = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: Show].self, from: $0) }
            ?? [:]
    }

    func show(forKey key: String) -> Show? {
        lock.lock(); defer { lock.unlock() }
        return shows[key]
    }

    /// Record a filed disc, replacing an earlier record of the same disc.
    func remember(series: SeriesMatch, disc: TVEpisodePlanner.DiscRecord, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        var show = shows[key] ?? Show(series: series, discs: [])
        show.series = series
        show.discs.removeAll { old in
            if let identity = disc.identity, old.identity == identity { return true }
            return old.season == disc.season && old.disc != nil && old.disc == disc.disc && old.identity == nil
        }
        show.discs.append(disc)
        shows[key] = show
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(shows) { try? data.write(to: fileURL, options: .atomic) }
    }
}

/// Files a ripped TV disc into the TV library: finds the series and season,
/// works out which episodes the disc holds, and moves each episode to
/// `TV Shows/Show (Year)/Season NN/Show (Year) - SNNEMM - Title.mkv`. Extras go
/// to the show's `Featurettes` folder. When it can't be sure, nothing moves and
/// the reason comes back so the rip can wait for review.
enum TVLibraryFiler {

    enum Outcome: Equatable {
        case filed(summary: String, seasonFolder: String)
        case unsure(String)
    }

    /// Network lookups are synchronous here (this runs after a rip, off the main
    /// thread) and give up after this long.
    static let lookupTimeout: TimeInterval = 20

    /// `file` with its defaults, as `ContentRouter` calls it.
    static let defaultFiler: TVFiling = {
        file(folderPath: $0, discName: $1, discIdentity: $2, titles: $3, strict: $4)
    }

    static func file(folderPath: String,
                     discName: String,
                     discIdentity: String?,
                     titles: [RippedTitle],
                     strict: Bool = true,
                     settings: SettingsManager = .shared,
                     provider: TVMetadataProvider = MetadataProviders.tv,
                     memory: TVSeriesMemory = .shared,
                     history: RipHistoryStore = .shared,
                     fileManager: FileManager = .default) -> Outcome {
        let episodes = titles.filter { $0.isEpisode && fileManager.fileExists(atPath: $0.path) }
        let extras = titles.filter { !$0.isEpisode && fileManager.fileExists(atPath: $0.path) }
        guard !episodes.isEmpty else { return .unsure("No episode files were found in the rip.") }

        let root = settings.libraryRoot(.tvShows)
        guard !root.isEmpty else { return .unsure("No TV Shows folder is set.") }

        let label = TVDiscLabel(volumeName: discName)
        let remembered = memory.show(forKey: label.showKey)
        guard let series = remembered?.series ?? findSeries(label.query, provider: provider) else {
            return .unsure("No TV series called “\(label.query)” was found.")
        }

        // Season: from the label, else the season this show's last disc was in.
        let lastSeason = remembered?.discs.last?.season
        // Nothing names the season (the label names neither a season nor a
        // disc, and no disc of this show was filed before): the episodes'
        // own durations can, by matching them against the series' episode
        // runtimes — discs hold consecutive episodes, so the season whose
        // runtimes match in order names both the season and the episodes.
        // Skips the "which season is this?" review stop when it succeeds.
        if label.season == nil, lastSeason == nil, episodes.count >= 2,
           !isAlreadyFiled(discIdentity, in: remembered) {
            switch identifySeasonByRuntime(series: series, episodeDurations: episodes.map(\.durationSeconds),
                                           provider: provider) {
            case .matched(let season, let first, let listing):
                return fileEpisodes(folderPath: folderPath, discName: discName, discIdentity: discIdentity,
                                    series: series, season: season, first: first, listing: listing,
                                    episodes: episodes, extras: extras, label: label, remembered: remembered,
                                    settings: settings, memory: memory, history: history, fileManager: fileManager)
            case .ambiguous(let reason):
                if strict { return .unsure(reason) }
                // The user already said this is TV: fall through to the guess.
            case .noMatch:
                break  // No runtimes to match (OMDb lists none), or nothing matched: guess.
            }
        }
        let season = label.season ?? lastSeason ?? 1
        guard let listing = fetchSeason(season, of: series, provider: provider) else {
            return .unsure("Couldn't get the episode list for \(series.displayName) season \(season).")
        }
        if strict, label.season == nil, lastSeason == nil, (listing.seasonCount ?? 1) > 1 {
            return .unsure("\(series.displayName) has \(listing.seasonCount ?? 0) seasons and the disc label "
                           + "doesn't say which one this is.")
        }

        let plan = TVEpisodePlanner.firstEpisode(
            season: season, disc: label.disc, identity: discIdentity, episodeCount: episodes.count,
            seasonEpisodeTotal: listing.episodes.map(\.number).max(),
            previous: remembered?.discs ?? [], strict: strict)
        let first: Int
        switch plan {
        case .unsure(let reason): return .unsure(reason)
        case .start(let start): first = start
        }

        return fileEpisodes(folderPath: folderPath, discName: discName, discIdentity: discIdentity,
                            series: series, season: season, first: first, listing: listing,
                            episodes: episodes, extras: extras, label: label, remembered: remembered,
                            settings: settings, memory: memory, history: history, fileManager: fileManager)
    }

    // MARK: - Pieces

    private static func findSeries(_ query: String, provider: TVMetadataProvider) -> SeriesMatch? {
        let candidates = [query] + DiscTitleQuery.candidates(fromVolumeName: query).filter { $0 != query }
        for candidate in candidates {
            let matches = wait { done in provider.searchSeries(query: candidate, completion: done) } ?? []
            if let match = matches.first(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame })
                ?? matches.first {
                return match
            }
        }
        return nil
    }

    private static func fetchSeason(_ number: Int, of series: SeriesMatch,
                                    provider: TVMetadataProvider) -> SeasonListing? {
        wait { done in provider.season(number, of: series, completion: done) }.flatMap { $0 }
    }

    private static func wait<T>(_ call: (@escaping (T) -> Void) -> Void) -> T? {
        let done = DispatchSemaphore(value: 0)
        var result: T?
        let lock = NSLock()
        call { value in lock.lock(); result = value; lock.unlock(); done.signal() }
        guard done.wait(timeout: .now() + lookupTimeout) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return result
    }

    /// Move the episodes into their season folder and the extras into the
    /// show's Featurettes folder, then record the disc. Shared by the
    /// label/memory path and the runtime-identified path.
    private static func fileEpisodes(folderPath: String, discName: String, discIdentity: String?,
                                     series: SeriesMatch, season: Int, first: Int, listing: SeasonListing,
                                     episodes: [RippedTitle], extras: [RippedTitle], label: TVDiscLabel,
                                     remembered: TVSeriesMemory.Show?, settings: SettingsManager,
                                     memory: TVSeriesMemory, history: RipHistoryStore,
                                     fileManager: FileManager) -> Outcome {
        let root = settings.libraryRoot(.tvShows)
        let seasonFolder = TVLibraryNaming.seasonFolder(for: series, season: season, in: root)
        // A re-rip of a disc filed before replaces its episodes; anything else
        // never overwrites an episode file that's already there.
        let isReRip = discIdentity.map { identity in
            remembered?.discs.contains { $0.identity == identity } ?? false
        } ?? false
        do {
            try fileManager.createDirectory(atPath: seasonFolder, withIntermediateDirectories: true)
            for (offset, title) in episodes.enumerated() {
                let number = first + offset
                let name = TVLibraryNaming.episodeFileName(series: series, season: season, episode: number,
                                                           title: listing.episode(number)?.title)
                let destination = (seasonFolder as NSString).appendingPathComponent(name)
                try place(title.path, at: destination, replacing: isReRip, fileManager: fileManager)
            }
            if !extras.isEmpty {
                let featurettes = (TVLibraryNaming.showFolder(for: series, in: root) as NSString)
                    .appendingPathComponent("Featurettes")
                try fileManager.createDirectory(atPath: featurettes, withIntermediateDirectories: true)
                for extra in extras {
                    let name = MusicLibraryNaming.safe("\(discName) - "
                        + ((extra.path as NSString).lastPathComponent as NSString).deletingPathExtension) + ".mkv"
                    try place(extra.path, at: (featurettes as NSString).appendingPathComponent(name),
                              replacing: isReRip, fileManager: fileManager)
                }
            }
        } catch {
            return .unsure("Couldn't move the episodes into \(seasonFolder): \(error.localizedDescription)")
        }

        memory.remember(series: series,
                        disc: TVEpisodePlanner.DiscRecord(identity: discIdentity, season: season, disc: label.disc,
                                                          firstEpisode: first, episodeCount: episodes.count),
                        forKey: label.showKey)
        ContentRouter.recordFolderMove(from: folderPath, to: seasonFolder)
        history.updateOutputLocation(from: folderPath, to: seasonFolder)
        removeIfOnlyMetadata(folderPath, fileManager: fileManager)

        let last = first + episodes.count - 1
        let range = first == last ? String(format: "E%02d", first) : String(format: "E%02d–E%02d", first, last)
        return .filed(summary: "Filed \(discName) as \(series.displayName) "
                      + String(format: "S%02d", season) + range + " in \(seasonFolder)",
                      seasonFolder: seasonFolder)
    }

    /// A re-rip of a disc already filed under this identity: its season and
    /// episode numbers are known, so nothing needs identifying again.
    private static func isAlreadyFiled(_ discIdentity: String?, in remembered: TVSeriesMemory.Show?) -> Bool {
        guard let identity = discIdentity else { return false }
        return remembered?.discs.contains { $0.identity == identity } ?? false
    }

    // MARK: - Season identification by episode runtimes

    /// How closely a disc episode's duration must match a listed episode's
    /// runtime: TMDB runtimes are rounded to the minute, and a PAL disc runs
    /// ~4% fast (shorter), so accept the larger of a 5% band and 4 minutes.
    static let runtimeToleranceFraction = 0.05
    static let runtimeToleranceMinutes = 4.0
    /// Runtime identification only searches this many seasons of a series.
    static let maxSeasonsToSearch = 12

    /// What matching a disc's episode durations against a series' episode
    /// runtimes concluded.
    enum RuntimeIdentification: Equatable {
        /// The episodes are a contiguous run of this season, starting at this
        /// episode number.
        case matched(season: Int, firstEpisode: Int, listing: SeasonListing)
        /// No season's runtimes matched (or the provider lists no runtimes).
        case noMatch
        /// Several seasons matched; the reason goes to the review queue.
        case ambiguous(String)
    }

    /// Identify a disc's season and episodes by their durations: discs hold
    /// consecutive episodes, so the season whose episode runtimes match the
    /// disc's episode durations in order — within PAL/rounding tolerance —
    /// names the season and the absolute episode numbers, without a label or
    /// memory saying either. TMDB lists runtimes; OMDb doesn't, so with OMDb
    /// this returns `.noMatch` and the caller falls back to guessing.
    static func identifySeasonByRuntime(series: SeriesMatch, episodeDurations: [Double],
                                        provider: TVMetadataProvider) -> RuntimeIdentification {
        guard episodeDurations.count >= 2,
              let firstListing = fetchSeason(1, of: series, provider: provider),
              let seasonCount = firstListing.seasonCount, seasonCount > 1 else { return .noMatch }
        var matches: [(season: Int, first: Int, error: Double, listing: SeasonListing)] = []
        if let match = runtimeMatch(in: firstListing, discDurations: episodeDurations) {
            // A frame-close match is conclusive; no other season will beat it.
            if match.meanError <= 0.01 {
                return .matched(season: 1, firstEpisode: match.first, listing: firstListing)
            }
            matches.append((1, match.first, match.meanError, firstListing))
        }
        for season in 2...min(seasonCount, maxSeasonsToSearch) {
            guard let listing = fetchSeason(season, of: series, provider: provider),
                  let match = runtimeMatch(in: listing, discDurations: episodeDurations) else { continue }
            if match.meanError <= 0.01 {
                return .matched(season: season, firstEpisode: match.first, listing: listing)
            }
            matches.append((season, match.first, match.meanError, listing))
        }
        guard !matches.isEmpty else { return .noMatch }
        matches.sort { $0.error == $1.error ? $0.season < $1.season : $0.error < $1.error }
        let best = matches[0]
        // One season, or a winner twice as close as the runner-up.
        if matches.count == 1 || best.error * 2 < matches[1].error {
            return .matched(season: best.season, firstEpisode: best.first, listing: best.listing)
        }
        let seasons = matches.map(\.season).sorted().map(String.init).joined(separator: ", ")
        return .ambiguous("Several seasons of \(series.displayName) match these episode "
                          + "lengths (seasons \(seasons)); it isn't clear which one this disc is.")
    }

    /// The contiguous run of episodes in `listing` whose runtimes match the
    /// disc's episode durations in order — the best (lowest mean relative
    /// error) run wins, or nil when no run matches throughout.
    static func runtimeMatch(in listing: SeasonListing, discDurations: [Double])
        -> (first: Int, meanError: Double)? {
        let count = discDurations.count
        guard count >= 2, listing.episodes.count >= count else { return nil }
        let disc = discDurations.map { $0 / 60 }
        var best: (first: Int, meanError: Double)?
        for start in 0...(listing.episodes.count - count) {
            let run = listing.episodes[start..<(start + count)]
            guard let firstNumber = run.first?.number, let lastNumber = run.last?.number,
                  lastNumber - firstNumber == count - 1 else { continue }
            var totalError = 0.0
            var allMatch = true
            for (episode, duration) in zip(run, disc) {
                guard let runtime = episode.runtimeMinutes else { allMatch = false; break }
                let tolerance = max(runtimeToleranceFraction * Double(runtime), runtimeToleranceMinutes)
                let error = abs(duration - Double(runtime))
                guard error <= tolerance else { allMatch = false; break }
                totalError += error / Double(max(runtime, 1))
            }
            if allMatch {
                let meanError = totalError / Double(count)
                if best == nil || meanError < best!.meanError { best = (firstNumber, meanError) }
            }
        }
        return best
    }

    /// Move a finished file into the library so a media server never sees part
    /// of it: a rename on the same volume, otherwise a copy under a hidden name,
    /// a rename, and then the source is removed. An existing file of the same
    /// name is replaced only when `replacing`; otherwise this one gets " (2)".
    static func place(_ source: String, at requested: String, replacing: Bool,
                      fileManager: FileManager = .default) throws {
        let destination = try LibraryFiles.placeFile(source, at: requested, replacing: replacing,
                                                     fileManager: fileManager)
        ContentRouter.recordFileMove(from: source, to: destination)
    }

    /// The rip folder once its videos have moved out holds only Spindle's own
    /// notes (disc_info.json, a film .nfo written before it was known to be TV);
    /// remove it then.
    private static func removeIfOnlyMetadata(_ folder: String, fileManager: FileManager) {
        let leftovers: Set<String> = ["disc_info.json", "rip_complete.json", ".DS_Store"]
        guard let names = try? fileManager.contentsOfDirectory(atPath: folder),
              names.allSatisfy({ leftovers.contains($0) || $0.hasSuffix(".nfo") }) else { return }
        try? fileManager.removeItem(atPath: folder)
    }
}
