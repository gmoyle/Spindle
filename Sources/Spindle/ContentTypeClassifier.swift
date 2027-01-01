import Foundation

/// Whether a ripped disc holds a movie or an episodic TV season. This is the
/// content distinction Plex libraries care about (Movies vs. TV Shows), and it
/// is orthogonal to disc *format* (DVD/Blu-ray/UHD), which `MediaRipper.MediaType`
/// already covers.
enum ContentType: String, Codable {
    case movie
    case tvShow
    case unknown

    /// Human-readable label for UI (the Movie/TV toggle, review queue rows).
    var displayName: String {
        switch self {
        case .movie: return "Movie"
        case .tvShow: return "TV Show"
        case .unknown: return "Unknown"
        }
    }
}

/// Classifies a disc as movie vs. TV season from the durations of the titles
/// the rip enumerates. A disc doesn't state its content type, so we infer it
/// from structure: a TV season disc holds several similar-length episodes, or
/// a "play all" title that joins them; a movie disc holds one dominant
/// feature plus short extras.
///
/// This is a best-effort guess. It returns a `Classification` carrying both the
/// verdict and a confidence, so callers can auto-route high-confidence guesses
/// and defer ambiguous ones to the user's review queue. A wrong TV verdict is
/// caught downstream: TV filing needs the label to name a real series, so a
/// misread movie disc waits for review instead of being misfiled.
enum ContentTypeClassifier {

    struct Classification: Equatable {
        let type: ContentType
        /// 0…1. High means the structure strongly matches one shape.
        let confidence: Double
    }

    // Tunables for the episodic-cluster heuristic.
    /// Episode runtimes typically fall in this band (minutes). Below it is
    /// extras/trailers; the top reaches feature-length episodes (Columbo runs
    /// 75–100 minutes an episode) but stays under a film.
    static let episodeMinMinutes: Double = 18
    static let episodeMaxMinutes: Double = 110
    /// A movie's main feature is at least this long (minutes).
    static let featureMinMinutes: Double = 70
    /// Titles within this fractional spread of each other count as "same length".
    static let clusterTolerance: Double = 0.20
    /// Need at least this many similar-length titles to call it a season —
    /// unless a play-all join says otherwise (see `playAllJoin`).
    static let minEpisodesForSeason = 3
    /// A title this close to the sum of other titles is their "play all" join.
    static let playAllSumTolerance: Double = 0.04
    /// Titles shorter than this can't join into a play-all (extras, junk).
    static let minSummandMinutes: Double = 40

    /// Classify from title durations in **seconds**. Order-independent.
    static func classify(titleDurationsSeconds: [Int]) -> Classification {
        let minutes = titleDurationsSeconds
            .map { Double($0) / 60.0 }
            .filter { $0 > 0 }
            .sorted()

        guard !minutes.isEmpty else {
            return Classification(type: .unknown, confidence: 0)
        }

        // Episodic signal 1: the largest cluster of similar-length titles that
        // sit inside the episode band.
        let episodeCandidates = minutes.filter { $0 >= episodeMinMinutes && $0 <= episodeMaxMinutes }
        let cluster = largestSimilarCluster(episodeCandidates, tolerance: clusterTolerance)
        var tvConfidence: Double?
        if cluster.count >= minEpisodesForSeason {
            // Confidence grows with how many episodes cluster and how tight it is.
            let coverage = Double(cluster.count) / Double(minutes.count)
            tvConfidence = min(1.0, 0.55 + 0.1 * Double(cluster.count - minEpisodesForSeason) + 0.2 * coverage)
        }

        // Episodic signal 2: a "play all" join — one title is the sum of two
        // or more feature-length titles. This catches seasons the band misses
        // (episodes longer than `episodeMaxMinutes`) and discs with only two
        // episodes, below `minEpisodesForSeason`: a movie never carries its
        // own concatenated cut as a separate title.
        if let join = playAllJoin(titleDurationsSeconds: titleDurationsSeconds) {
            let tightness: Double = join.matchError <= 0.01 ? 0.10 : 0.05
            let confidence = min(0.95, 0.75 + 0.05 * Double(join.partMinutes.count - 2) + tightness)
            tvConfidence = max(tvConfidence ?? 0, confidence)
        }

        if let confidence = tvConfidence {
            return Classification(type: .tvShow, confidence: confidence)
        }

        // Movie signal: a single dominant feature-length title.
        let longest = minutes.last ?? 0
        let hasFeature = longest >= featureMinMinutes

        // Decide. An episodic cluster is the strongest signal for TV; a lone
        // long feature with no cluster is the strongest signal for a movie.
        if hasFeature {
            // A dominant feature that's clearly longer than everything else is a
            // confident movie; a feature with other longish titles is less sure.
            // Copies of the feature within 1% of its length (DVDs often carry
            // the same movie as two titles, e.g. for seamless branching) are the
            // same feature, not competing titles.
            let secondLongest = minutes.dropLast().last { $0 < longest * 0.99 } ?? 0
            let dominance = secondLongest > 0 ? (longest - secondLongest) / longest : 1.0
            let confidence = min(1.0, 0.6 + 0.35 * dominance)
            return Classification(type: .movie, confidence: confidence)
        }

        // Neither shape fit (e.g. a handful of medium titles, or only extras).
        // Guess based on count but flag low confidence for user review.
        if minutes.count == 1 {
            return Classification(type: .movie, confidence: 0.4)
        }
        return Classification(type: .unknown, confidence: 0.2)
    }

    // MARK: - Play-all joins

    /// A "play all" title joined from the disc's own episodes: the joined
    /// title's duration, the parts it joins (longest first), and how closely
    /// their sum matches it (`0.0002` for a frame-exact join).
    struct PlayAllJoin: Equatable {
        let joinedMinutes: Double
        let partMinutes: [Double]
        /// |Σ parts − joined| ÷ joined.
        let matchError: Double
    }

    /// Find a play-all join in title durations (**seconds**), or nil. Parts
    /// are at least `minSummandMinutes`, so extras and junk can't form one.
    /// Each candidate join is tried longest-first, so the biggest join on the
    /// disc wins. Discs carry a handful of titles, so the search is instant.
    static func playAllJoin(titleDurationsSeconds: [Int]) -> PlayAllJoin? {
        let minutes = titleDurationsSeconds
            .map { Double($0) / 60.0 }
            .filter { $0 >= minSummandMinutes }
            .sorted(by: >)
        // At least the join plus two parts.
        guard minutes.count >= 3 else { return nil }
        for (index, joined) in minutes.enumerated() {
            let rest = Array(minutes[(index + 1)...])
            guard rest.count >= 2 else { break }
            if let parts = subsetSumming(to: joined, from: rest) {
                let sum = parts.reduce(0, +)
                return PlayAllJoin(joinedMinutes: joined, partMinutes: parts,
                                   matchError: abs(sum - joined) / joined)
            }
        }
        return nil
    }

    /// The first subset of `candidates` (longest first) with two or more
    /// values summing to `target` within `playAllSumTolerance`.
    private static func subsetSumming(to target: Double, from candidates: [Double]) -> [Double]? {
        let slack = playAllSumTolerance * target
        func search(_ index: Int, _ chosen: [Double], _ remaining: Double) -> [Double]? {
            if chosen.count >= 2, abs(remaining) <= slack {
                return chosen
            }
            guard index < candidates.count, remaining > -slack else { return nil }
            let value = candidates[index]
            if value <= remaining + slack,
               let found = search(index + 1, chosen + [value], remaining - value) {
                return found
            }
            return search(index + 1, chosen, remaining)
        }
        return search(0, [], target)
    }

    /// The largest subset of `values` that are all within `tolerance` of a common
    /// center — i.e. the biggest group of "same length" titles. Values must be
    /// pre-sorted ascending.
    static func largestSimilarCluster(_ values: [Double], tolerance: Double) -> [Double] {
        guard !values.isEmpty else { return [] }
        var best: [Double] = []
        // Sliding window: for each start, extend while the span stays within
        // tolerance of the window's smallest element.
        var start = 0
        for end in 0..<values.count {
            while values[end] - values[start] > tolerance * values[start] {
                start += 1
            }
            let window = Array(values[start...end])
            if window.count > best.count { best = window }
        }
        return best
    }
}
