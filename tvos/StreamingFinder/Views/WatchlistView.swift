import SwiftUI

/// The shared watchlist: movies and series together. Series with the newest episode come first,
/// then movies (most recently added first); whatever the people watching have already seen, or
/// are caught up with, goes to the bottom until a new episode airs.
/// Titles are added and removed on their title page; the list is shared with the web app.
struct WatchlistView: View {
    @EnvironmentObject var store: CatalogStore
    @EnvironmentObject var watched: WatchedStore
    /// "" = movies and series, otherwise "movie" or "tv". Remembered between launches.
    @AppStorage("watchlist.kind") private var kindFilter = ""
    /// Who is watching: "" = everyone, otherwise one person. Remembered between launches.
    @AppStorage("watchlist.viewer") private var viewer = ""

    private var viewers: [String] { watched.people.contains(viewer) ? [viewer] : watched.people }

    /// A watchlist entry whose title is in neither catalog any more.
    private struct Gone: Identifiable {
        let id: String
        let entry: WatchlistEntry

        var label: String {
            let name = entry.title ?? id
            return entry.year.map { "\(name) (\($0))" } ?? name
        }
    }

    private var titles: [Title] {
        let today = Filters.isoDay(Date())
        let viewers = self.viewers
        /// 0: a series with a dated episode, 1: movies and undated series, 2: done for whoever is watching.
        struct Key { let group: Int; let latest: String; let added: String }
        var keys: [String: Key] = [:]
        let listed = (store.titles(.movie) + store.titles(.tv)).filter { watched.isOnWatchlist($0) }
        for t in listed {
            let latest = t.latestEpisode(today: today)?.airDate ?? ""
            let group = watched.isDone(t, for: viewers, today: today) ? 2 : latest.isEmpty ? 1 : 0
            keys[t.id] = Key(group: group, latest: latest, added: watched.watchlist[t.id]?.added ?? "")
        }
        return listed.sorted { a, b in
            guard let x = keys[a.id], let y = keys[b.id] else { return false }
            if x.group != y.group { return x.group < y.group }
            if x.latest != y.latest { return x.latest > y.latest }
            return x.added == y.added ? a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending : x.added > y.added
        }
    }

    private func gone(besides titles: [Title]) -> [Gone] {
        guard store.hasData else { return [] }
        let known = Set(titles.map(\.id))
        return watched.watchlist
            .filter { !known.contains($0.key) }
            .map { Gone(id: $0.key, entry: $0.value) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    var body: some View {
        // Work out what has left the catalog from the whole list, then narrow both to the chosen kind.
        let everything = self.titles
        let shown = everything.filter { kindFilter.isEmpty || $0.kind == kindFilter }
        let missing = gone(besides: everything).filter { kindFilter.isEmpty || $0.id.hasPrefix(kindFilter + "-") }
        let isEmpty = watched.watchlist.isEmpty
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !isEmpty {
                        HStack(spacing: 40) {
                            Picker("Show", selection: $kindFilter) {
                                Text("All").tag("")
                                Text("Movies").tag("movie")
                                Text("Series").tag("tv")
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 700)
                            if !watched.people.isEmpty {
                                Text("Who’s watching").foregroundStyle(.secondary)
                                Picker("Who’s watching", selection: $viewer) {
                                    Text("Everyone").tag("")
                                    ForEach(watched.people, id: \.self) { Text($0).tag($0) }
                                }
                                .pickerStyle(.segmented)
                                .frame(maxWidth: CGFloat(200 * (watched.people.count + 1)))
                            }
                        }
                    }
                    if shown.isEmpty && missing.isEmpty {
                        Text(isEmpty ? "Your watchlist is empty.\nOpen a movie or series and choose Add to Watchlist."
                                     : "No \(kindFilter == "tv" ? "series" : "movies") on your watchlist.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                            .padding(.top, 80).frame(maxWidth: .infinity)
                    } else {
                        Text("\(shown.count + missing.count) on your watchlist").font(.callout).foregroundStyle(.secondary)
                        TitleGrid(titles: shown, viewers: viewers)
                    }
                    if !missing.isEmpty {
                        Text("Not on your services right now").font(.headline).padding(.top, 20)
                        ForEach(missing) { item in
                            HStack(spacing: 30) {
                                Text(item.label)
                                Spacer()
                                Button("Remove") { Task { await watched.removeFromWatchlist(id: item.id) } }
                            }
                        }
                    }
                }
                .padding(.horizontal, 60).padding(.top, 20).padding(.bottom, 60)
            }
            .navigationDestination(for: Title.self) { DetailView(title: $0) }
        }
        .task { await watched.load() }   // pick up titles added from a phone or the web
    }
}
