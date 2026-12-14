import Foundation

/// Which catalog a title belongs to. Mirrors `kind` in the JSON.
enum Kind: String, CaseIterable, Codable, Identifiable {
    case movie, tv
    var id: String { rawValue }
    var label: String { self == .movie ? "Movies" : "TV Series" }
    var noun: String { self == .movie ? "movies" : "series" }
    var dataFile: String { self == .movie ? "data/movies.json" : "data/tv.json" }
}

/// Rotten Tomatoes scores as written by sync.py.
struct RTScores: Codable, Hashable {
    var url: String?
    var status: String?
    var criticScore: Int?
    var criticCount: Int?
    var certifiedFresh: Bool?
    var audienceScore: Int?
    var audienceCount: String?

    var hasScores: Bool { criticScore != nil || audienceScore != nil }
    var isCertified: Bool { certifiedFresh ?? false }
}

/// An episode of a series as written by sync.py: `last_episode` and `next_episode`.
struct EpisodeInfo: Codable, Hashable {
    var airDate: String?
    var season: Int?
    var episode: Int?
    var name: String?
    var type: String?    // "standard", "finale" or "mid_season"

    /// "S4 E8 “Cut”": whatever of the number and the name is known. TMDB's placeholder
    /// names ("Episode 8") are left out.
    var label: String {
        var parts: [String] = []
        if let season, let episode { parts.append("S\(season) E\(episode)") }
        if let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
           name.range(of: #"^episode\s*#?\d+$"#, options: [.regularExpression, .caseInsensitive]) == nil {
            parts.append("“\(name)”")
        }
        return parts.joined(separator: " ")
    }
}

/// One movie or series from data/movies.json or data/tv.json.
/// Decoded with `.convertFromSnakeCase`, so `tmdb_id` -> `tmdbId` etc.
struct Title: Codable, Hashable, Identifiable {
    var kind: String
    var tmdbId: Int
    var imdbId: String?
    var title: String
    var originalTitle: String?
    var year: Int?
    var releaseDate: String?
    var overview: String?
    var runtime: Int?
    var seasons: Int?
    var episodes: Int?
    var endYear: Int?
    var status: String?
    var lastAirDate: String?
    var lastEpisode: EpisodeInfo?
    var nextEpisode: EpisodeInfo?
    var genres: [String]
    var poster: String?
    var posterLarge: String?
    var backdrop: String?
    var trailerYoutubeKey: String?
    var services: [String]
    var added: [String: String]
    var addedAt: String?
    var watchUrls: [String: String]
    var watchAppUrls: [String: String]
    var watchUrlLevels: [String: String]
    var justwatchLink: String?
    var rt: RTScores

    var id: String { "\(kind)-\(tmdbId)" }
    var isTV: Bool { kind == "tv" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "movie"
        tmdbId = try c.decode(Int.self, forKey: .tmdbId)
        imdbId = try c.decodeIfPresent(String.self, forKey: .imdbId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        originalTitle = try c.decodeIfPresent(String.self, forKey: .originalTitle)
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        releaseDate = try c.decodeIfPresent(String.self, forKey: .releaseDate)
        overview = try c.decodeIfPresent(String.self, forKey: .overview)
        runtime = try c.decodeIfPresent(Int.self, forKey: .runtime)
        seasons = try c.decodeIfPresent(Int.self, forKey: .seasons)
        episodes = try c.decodeIfPresent(Int.self, forKey: .episodes)
        endYear = try c.decodeIfPresent(Int.self, forKey: .endYear)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        // Newer than the rest of the file: a shape this build does not expect must not sink the catalog.
        lastAirDate = try? c.decodeIfPresent(String.self, forKey: .lastAirDate)
        lastEpisode = try? c.decodeIfPresent(EpisodeInfo.self, forKey: .lastEpisode)
        nextEpisode = try? c.decodeIfPresent(EpisodeInfo.self, forKey: .nextEpisode)
        genres = try c.decodeIfPresent([String].self, forKey: .genres) ?? []
        poster = try c.decodeIfPresent(String.self, forKey: .poster)
        posterLarge = try c.decodeIfPresent(String.self, forKey: .posterLarge)
        backdrop = try c.decodeIfPresent(String.self, forKey: .backdrop)
        trailerYoutubeKey = try c.decodeIfPresent(String.self, forKey: .trailerYoutubeKey)
        services = try c.decodeIfPresent([String].self, forKey: .services) ?? []
        added = try c.decodeIfPresent([String: String].self, forKey: .added) ?? [:]
        addedAt = try c.decodeIfPresent(String.self, forKey: .addedAt)
        watchUrls = try c.decodeIfPresent([String: String].self, forKey: .watchUrls) ?? [:]
        watchAppUrls = try c.decodeIfPresent([String: String].self, forKey: .watchAppUrls) ?? [:]
        watchUrlLevels = try c.decodeIfPresent([String: String].self, forKey: .watchUrlLevels) ?? [:]
        justwatchLink = try c.decodeIfPresent(String.self, forKey: .justwatchLink)
        rt = try c.decodeIfPresent(RTScores.self, forKey: .rt) ?? RTScores()
    }

    // MARK: display helpers

    /// "2016–2022", "2022–" (still running) or "1995".
    var yearsLabel: String {
        guard let year else { return "" }
        if !isTV { return String(year) }
        guard let endYear else { return "\(year)–" }
        return endYear == year ? String(year) : "\(year)–\(endYear)"
    }

    /// "121 min" or "3 seasons · 50 min".
    var lengthLabel: String {
        if isTV {
            var parts: [String] = []
            if let seasons { parts.append("\(seasons) season\(seasons == 1 ? "" : "s")") }
            if let runtime { parts.append("\(runtime) min") }
            return parts.joined(separator: " · ")
        }
        return runtime.map { "\($0) min" } ?? ""
    }

    var metaLine: String { [yearsLabel, lengthLabel].filter { !$0.isEmpty }.joined(separator: " · ") }

    // MARK: episodes (series only)

    var isOver: Bool { status == "Ended" || status == "Canceled" }

    /// The newest episode that has aired, nil for movies and series without dates. The sync runs
    /// about weekly, so an episode it listed as upcoming may have aired since; that one then
    /// counts as the latest. `today` is an ISO day (`Filters.isoDay`).
    func latestEpisode(today: String) -> EpisodeInfo? {
        guard isTV else { return nil }
        if let next = nextEpisode, let date = next.airDate, date <= today { return next }
        if let last = lastEpisode, last.airDate != nil { return last }
        return lastAirDate.map { EpisodeInfo(airDate: $0) }
    }

    /// The next scheduled episode, if the sync saw one and its date is still ahead.
    func upcomingEpisode(today: String) -> EpisodeInfo? {
        guard isTV, let next = nextEpisode, let date = next.airDate, date > today else { return nil }
        return next
    }

    /// Whether a "watched" mark made on `day` still stands. On a series a mark means "watched up
    /// to that day", so it lapses once an episode airs after it. Marks on movies, and marks with
    /// no day, never lapse.
    func markIsCurrent(_ day: String, today: String) -> Bool {
        guard isTV, !day.isEmpty, let latest = latestEpisode(today: today)?.airDate else { return true }
        return latest <= day
    }

    /// Card line: "Latest ep. 2026-12-13" ("Final ep." once the series is over).
    func latestLabel(today: String) -> String? {
        latestEpisode(today: today)?.airDate.map { "\(isOver ? "Final" : "Latest") ep. \($0)" }
    }

    /// Title page: "Latest episode S4 E8 “Cut” · 2026-09-16 (season finale)   ·   Next episode S5 E1 · 2027-01-05".
    func episodesLine(today: String) -> String? {
        func describe(_ heading: String, _ e: EpisodeInfo) -> String {
            let body = [e.label, e.airDate ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            let kind: String? = e.type == "mid_season" ? "mid-season finale"
                : e.type == "finale" ? (status == "Ended" ? "series finale" : "season finale") : nil
            return "\(heading) \(body)" + (kind.map { " (\($0))" } ?? "")
        }
        let parts = [latestEpisode(today: today).map { describe(isOver ? "Final episode" : "Latest episode", $0) },
                     upcomingEpisode(today: today).map { describe("Next episode", $0) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "   ·   ")
    }

    /// ISO date for release comparisons, falling back to the year.
    var releaseKey: String? { releaseDate ?? year.map { "\($0)-01-01" } }

    /// Latest "first seen" date among the given services (nil = any service).
    func addedKey(services only: Set<String>?) -> String? {
        var best: String?
        for (name, date) in added {
            if let only, !only.contains(name) { continue }
            if best == nil || date > best! { best = date }
        }
        return best
    }

    var combinedScore: Double? {
        switch (rt.criticScore, rt.audienceScore) {
        case (nil, nil): return nil
        case (let c?, nil): return Double(c)
        case (nil, let a?): return Double(a)
        case (let c?, let a?): return Double(c + a) / 2
        }
    }
}

/// The whole JSON file.
struct Catalog: Codable {
    var generatedAt: String?
    var kind: String?
    var region: String?
    var services: [String]
    var trackingSince: String?
    var movies: [Title]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try c.decodeIfPresent(String.self, forKey: .generatedAt)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        region = try c.decodeIfPresent(String.self, forKey: .region)
        services = try c.decodeIfPresent([String].self, forKey: .services) ?? []
        trackingSince = try c.decodeIfPresent(String.self, forKey: .trackingSince)
        movies = try c.decodeIfPresent([Title].self, forKey: .movies) ?? []
    }

    var allGenres: [String] {
        Array(Set(movies.flatMap(\.genres))).sorted()
    }
}

/// Response of GET /api/watch-links.
struct WatchLinksResponse: Codable {
    var enabled: Bool?
    var fetched: Bool?
    var watchUrls: [String: String]?
    var watchAppUrls: [String: String]?
    var watchUrlLevels: [String: String]?
}

extension JSONDecoder {
    static var catalog: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
}

// MARK: - Filters

enum SortKey: String, CaseIterable, Codable, Identifiable {
    case critic, audience, combined, reviews, added, latest, newest, oldest, title
    var id: String { rawValue }

    /// The sorts offered for a kind: "Latest episode" only makes sense for series.
    static func available(for kind: Kind) -> [SortKey] { allCases.filter { kind == .tv || $0 != .latest } }

    var label: String {
        switch self {
        case .critic: return "Critic score"
        case .audience: return "Audience score"
        case .combined: return "Combined"
        case .reviews: return "Review count"
        case .added: return "Recently added"
        case .latest: return "Latest episode"
        case .newest: return "Newest"
        case .oldest: return "Oldest"
        case .title: return "Title"
        }
    }
}

/// Browse filters, one set per kind, persisted in UserDefaults.
struct Filters: Codable, Equatable {
    var services: Set<String> = []      // empty = all services; otherwise any of these
    var minCritic: Int = 0
    var minAudience: Int = 0
    var minReviews: Int = 20
    var certifiedOnly: Bool = false
    var genre: String? = nil
    var yearFrom: Int? = nil
    var addedWithinDays: Int? = nil
    var hideWatchedBy: Set<String> = []  // people whose watched titles are hidden
    var sort: SortKey = .critic

    static let scoreSteps = [0, 50, 60, 70, 80, 90]
    static let yearSteps: [Int?] = [nil, 2025, 2024, 2023, 2022, 2020, 2015, 2010, 2000, 1990]
    static let addedSteps: [Int?] = [nil, 7, 30, 90, 365]

    var isDefault: Bool { self == Filters() }

    static func load(_ kind: Kind) -> Filters {
        guard let data = UserDefaults.standard.data(forKey: "filters.\(kind.rawValue)"),
              let f = try? JSONDecoder().decode(Filters.self, from: data) else { return Filters() }
        return f
    }

    func save(_ kind: Kind) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "filters.\(kind.rawValue)")
        }
    }

    /// Filter + sort. `hidden` are title ids the user hid; `hideNoScore` drops titles without RT scores.
    func apply(_ titles: [Title], hidden: Set<String>, showHidden: Bool, hideNoScore: Bool,
               query: String = "", watched: [String: [String: String]] = [:]) -> [Title] {
        let search = TitleSearch(query)
        let today = Self.isoDay(Date())
        let onlyService: Set<String>? = services.isEmpty ? nil : services
        let yearKey = yearFrom.map { "\($0)-01-01" }
        let addedKeyMin: String? = addedWithinDays.flatMap { days in
            Calendar.current.date(byAdding: .day, value: -days, to: Date()).map(Self.isoDay)
        }
        var out = titles.filter { t in
            if hidden.contains(t.id) && !showHidden { return false }
            if !hideWatchedBy.isEmpty, let marks = watched[t.id],
               marks.contains(where: { hideWatchedBy.contains($0.key) && t.markIsCurrent($0.value, today: today) }) { return false }
            if !services.isEmpty, !t.services.contains(where: { services.contains($0) }) { return false }
            if hideNoScore && !t.rt.hasScores { return false }
            if minCritic > 0 && (t.rt.criticScore ?? -1) < minCritic { return false }
            if minAudience > 0 && (t.rt.audienceScore ?? -1) < minAudience { return false }
            if minReviews > 0, t.rt.criticScore != nil, (t.rt.criticCount ?? 0) < minReviews { return false }
            if certifiedOnly && !t.rt.isCertified { return false }
            if let genre, !t.genres.contains(genre) { return false }
            if let yearKey, (t.releaseKey ?? "") < yearKey { return false }
            if let addedKeyMin {
                guard let ak = t.addedKey(services: onlyService), ak >= addedKeyMin else { return false }
            }
            if !search.isEmpty && !search.matches(t) { return false }
            return true
        }
        let count = { (t: Title) in t.rt.criticCount ?? 0 }
        func desc(_ a: Int?, _ b: Int?) -> Bool? { let x = a ?? -1, y = b ?? -1; return x == y ? nil : x > y }
        out.sort { a, b in
            switch sort {
            case .critic: return desc(a.rt.criticScore, b.rt.criticScore) ?? (count(a) > count(b))
            case .audience: return desc(a.rt.audienceScore, b.rt.audienceScore) ?? (count(a) > count(b))
            case .combined:
                let x = a.combinedScore ?? -1, y = b.combinedScore ?? -1
                return x == y ? count(a) > count(b) : x > y
            case .reviews: return count(a) == count(b) ? (a.rt.criticScore ?? -1) > (b.rt.criticScore ?? -1) : count(a) > count(b)
            case .added:
                let x = a.addedKey(services: onlyService) ?? "", y = b.addedKey(services: onlyService) ?? ""
                return x == y ? (a.rt.criticScore ?? -1) > (b.rt.criticScore ?? -1) : x > y
            case .latest:
                let x = a.latestEpisode(today: today)?.airDate ?? "", y = b.latestEpisode(today: today)?.airDate ?? ""
                return x == y ? (a.rt.criticScore ?? -1) > (b.rt.criticScore ?? -1) : x > y
            case .newest: return desc(a.year, b.year) ?? (count(a) > count(b))
            case .oldest: return (a.year ?? 9999) == (b.year ?? 9999) ? count(a) > count(b) : (a.year ?? 9999) < (b.year ?? 9999)
            case .title: return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            }
        }
        return out
    }

    static func isoDay(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

/// Loose title matching for search, forgiving of how Siri dictation spells things.
struct TitleSearch {
    let words: [String]

    init(_ query: String) { words = Self.words(query) }

    var isEmpty: Bool { words.isEmpty }

    /// Every query word must start some word of the title (any order), so "100 years of solitude",
    /// "solitude hundred" and "one hundred yea" all find "One Hundred Years of Solitude".
    func matches(_ t: Title) -> Bool { rank(t) != nil }

    /// nil = no match; lower is better: 0 exact title, 1 title starts with the query, 2 query is a
    /// phrase inside the title, 3 words matched out of order.
    func rank(_ t: Title) -> Int? {
        [t.title, t.originalTitle].compactMap { $0 }.compactMap { rank(Self.words($0)) }.min()
    }

    private func rank(_ title: [String]) -> Int? {
        guard !words.isEmpty, words.allSatisfy({ w in title.contains { $0.hasPrefix(w) } }) else { return nil }
        if title == words { return 0 }
        func phrase(at i: Int) -> Bool {
            i + words.count <= title.count && zip(words, title[i...]).allSatisfy { $1.hasPrefix($0) }
        }
        if phrase(at: 0) { return 1 }
        if title.indices.contains(where: phrase) { return 2 }
        return 3
    }

    /// Lowercased words with accents, apostrophes and punctuation dropped and numbers spelled out,
    /// so "100 Years", "One Hundred Years" and "one-hundred years" all become the same words.
    static func words(_ s: String) -> [String] {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: posix)
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .replacingOccurrences(of: "&", with: " and ")
        var out: [String] = []
        for token in folded.components(separatedBy: CharacterSet.alphanumerics.inverted) where !token.isEmpty {
            if let n = Int(token), n < 1_000_000, let spelled = speller.string(from: NSNumber(value: n)) {
                out += spelled.components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
            } else {
                out.append(token)
            }
        }
        // "a hundred years" is said for "one hundred years".
        for i in out.indices.dropLast() where out[i] == "a" && ["hundred", "thousand", "million"].contains(out[i + 1]) {
            out[i] = "one"
        }
        return out
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let speller: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .spellOut
        return f
    }()
}
