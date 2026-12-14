import Foundation

/// One watchlist entry. The server keeps the title, year and poster with it so the entry
/// can still be shown after the title leaves every streaming service.
struct WatchlistEntry: Codable, Hashable {
    var added: String?
    var title: String?
    var year: Int?
    var poster: String?
}

/// People, "watched by" marks and the watchlist, shared with the web app through serve.py
/// (GET/POST /api/watched, POST /api/people, POST /api/watchlist). Cached locally so the
/// grid can filter offline.
@MainActor
final class WatchedStore: ObservableObject {
    struct Snapshot: Codable {
        var people: [String] = []
        var watched: [String: [String: String]] = [:]   // title id -> person -> date
        var watchlist: [String: WatchlistEntry]? = nil  // title id -> entry; nil from a server older than the watchlist
    }

    @Published private(set) var people: [String] = []
    @Published private(set) var watched: [String: [String: String]] = [:]
    @Published private(set) var watchlist: [String: WatchlistEntry] = [:]
    @Published private(set) var lastError: String?

    private let settings: ServerSettings
    private let cacheKey = "watched.snapshot"

    init(settings: ServerSettings) {
        self.settings = settings
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            apply(snap)
        }
    }

    /// Where one person stands with a title. On a series a mark means "watched up to that day":
    /// `behind` is a mark with an episode aired since.
    enum Mark { case none, current, behind }

    func mark(_ title: Title, by person: String, today: String) -> Mark {
        guard let day = watched[title.id]?[person] else { return .none }
        return title.markIsCurrent(day, today: today) ? .current : .behind
    }

    private func names(_ title: Title, _ wanted: Mark, _ today: String) -> [String] {
        (watched[title.id] ?? [:]).keys.filter { mark(title, by: $0, today: today) == wanted }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// People who have watched the title and, for a series, missed nothing since.
    func watchedBy(_ title: Title, today: String) -> [String] { names(title, .current, today) }

    /// People who watched the series up to some day, with an episode aired since.
    func behindBy(_ title: Title, today: String) -> [String] { names(title, .behind, today) }

    /// Done for now: every one of `viewers` has watched the movie or is caught up with the series.
    func isDone(_ title: Title, for viewers: [String], today: String) -> Bool {
        !viewers.isEmpty && viewers.allSatisfy { mark(title, by: $0, today: today) == .current }
    }

    /// GET /api/watched.
    func load() async {
        guard let url = settings.url("api/watched") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        apply(snap)
    }

    /// A press on a name: off if they are up to date, otherwise (no mark, or behind) marked as of today.
    func toggle(_ title: Title, person: String) async {
        let today = Filters.isoDay(Date())
        await setWatched(title, people: [person], on: mark(title, by: person, today: today) != .current)
    }

    /// Mark the title for `viewers` as of today, or take their marks off if they are all done with it.
    func toggleDone(_ title: Title, for viewers: [String]) async {
        let today = Filters.isoDay(Date())
        if isDone(title, for: viewers, today: today) {
            await setWatched(title, people: viewers, on: false)
        } else {   // leave the dates of those already up to date alone
            await setWatched(title, people: viewers.filter { mark(title, by: $0, today: today) != .current }, on: true)
        }
    }

    private func setWatched(_ title: Title, people: [String], on: Bool) async {
        let today = Filters.isoDay(Date())   // this Apple TV's day: the server's clock may be on tomorrow
        // optimistic
        var marks = watched[title.id] ?? [:]
        for person in people { marks[person] = on ? today : nil }
        watched[title.id] = marks.isEmpty ? nil : marks
        persist()
        for person in people {
            await post("api/watched", ["id": title.id, "person": person, "watched": on, "date": today])
        }
    }

    func isOnWatchlist(_ title: Title) -> Bool {
        watchlist[title.id] != nil
    }

    /// Add the title to the shared watchlist, or take it off.
    func toggleWatchlist(_ title: Title) async {
        let on = !isOnWatchlist(title)
        // optimistic
        watchlist[title.id] = on
            ? WatchlistEntry(added: Filters.isoDay(Date()), title: title.title, year: title.year, poster: title.poster)
            : nil
        persist()
        var body: [String: Any] = ["id": title.id, "on": on, "title": title.title]
        if let year = title.year { body["year"] = year }
        if let poster = title.poster { body["poster"] = poster }
        await post("api/watchlist", body)
    }

    /// Take an entry off by id, for entries whose title is no longer in the catalog.
    func removeFromWatchlist(id: String) async {
        watchlist[id] = nil
        persist()
        await post("api/watchlist", ["id": id, "on": false])
    }

    func addPerson(_ name: String) async {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !people.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) else { return }
        people.append(n)
        persist()
        await post("api/people", ["add": n])
    }

    func removePerson(_ name: String) async {
        people.removeAll { $0 == name }
        for (id, marks) in watched {
            var m = marks
            m[name] = nil
            watched[id] = m.isEmpty ? nil : m
        }
        persist()
        await post("api/people", ["remove": name])
    }

    // MARK: private

    private func apply(_ snap: Snapshot) {
        people = snap.people
        watched = snap.watched
        watchlist = snap.watchlist ?? [:]
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Snapshot(people: people, watched: watched, watchlist: watchlist)) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    /// POST JSON; on success the server's snapshot replaces ours.
    private func post(_ path: String, _ body: [String: Any]) async {
        guard let url = settings.url(path) else { lastError = "No server address set."; return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200, let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
                apply(snap)
                lastError = nil
            } else {
                let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                lastError = msg ?? "Server answered HTTP \(status)"
            }
        } catch {
            lastError = "Could not reach the server; change kept on this Apple TV only."
        }
    }
}
