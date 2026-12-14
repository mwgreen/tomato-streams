"""The sync pipeline: discover -> details -> RT scores -> data/movies.json."""
from __future__ import annotations

import logging
from collections import Counter
from dataclasses import dataclass, field

from lib.cache import MovieCache, is_fresh, now_iso
from lib.config import Config, Service
from lib.omdb import OMDbClient, extract_rt_critic_score, extract_rt_url
from lib.rottentomatoes import (STATUS_ERROR, STATUS_NOT_FOUND, STATUS_OK, RTError, RottenTomatoesClient,
                                RTScores, normalize_rt_url)
from lib.tmdb import TMDBClient, TMDBError, normalize_details
from lib.watchmode import WatchmodeClient, links_for_kind, map_sources_to_services

log = logging.getLogger(__name__)



@dataclass
class SyncSummary:
    discovered: int = 0
    kept: int = 0
    dropped_no_service: int = 0
    dropped_missing: int = 0
    per_service: Counter = field(default_factory=Counter)
    rt_status: Counter = field(default_factory=Counter)
    both_scores: int = 0
    any_score: int = 0
    scores_fetched: int = 0
    scores_cached: int = 0
    details_fetched: int = 0
    details_cached: int = 0
    omdb_used_today: int | None = None
    watch_links_fetched: int = 0
    watch_links_complete: int = 0
    watch_links_partial: int = 0
    watchmode_used_this_month: int | None = None
    failures: list[str] = field(default_factory=list)

    def format(self) -> str:
        lines = ["", "Sync summary", "------------",
                 f"Discovered {self.discovered} candidate titles, kept {self.kept} "
                 f"(dropped {self.dropped_no_service} with no matching subscription service, "
                 f"{self.dropped_missing} missing on TMDB)"]
        lines.append("Movies per service:")
        for name, n in sorted(self.per_service.items(), key=lambda kv: (-kv[1], kv[0])):
            lines.append(f"  {name:<20} {n}")
        lines.append(f"TMDB details: {self.details_fetched} fetched, {self.details_cached} from cache")
        lines.append(f"RT scores:    {self.scores_fetched} fetched, {self.scores_cached} from cache")
        lines.append(f"  both critic + audience score: {self.both_scores}/{self.kept}")
        lines.append(f"  at least one score:          {self.any_score}/{self.kept}")
        for status in (STATUS_OK, "no_scores", STATUS_NOT_FOUND, STATUS_ERROR):
            lines.append(f"  status {status:<10} {self.rt_status.get(status, 0)}")
        if self.omdb_used_today is not None:
            lines.append(f"OMDb requests used today: {self.omdb_used_today}")
        if self.watchmode_used_this_month is not None:
            lines.append(f"Watch links: {self.watch_links_complete} titles with a direct link for every service, "
                         f"{self.watch_links_partial} partial ({self.watch_links_fetched} Watchmode lookups this run, "
                         f"{self.watchmode_used_this_month} used this month)")
        if self.failures:
            lines.append(f"Failures ({len(self.failures)}):")
            lines.extend(f"  - {f}" for f in self.failures[:50])
            if len(self.failures) > 50:
                lines.append(f"  ... and {len(self.failures) - 50} more")
        return "\n".join(lines)


def match_services(provider_ids: list[int] | None, services: list[Service]) -> list[str]:
    """Names of configured services whose provider IDs intersect the movie's flatrate providers."""
    have = {int(p) for p in (provider_ids or []) if p is not None}
    return [s.name for s in services if have.intersection(s.provider_ids)]


# ---------------------------------------------------------------------------
# Step 1: discovery
# ---------------------------------------------------------------------------
def discover(tmdb: TMDBClient, cache: MovieCache, cfg: Config, services: list[Service],
             full: bool, summary: SyncSummary, kind: str = "movie") -> dict[int, dict]:
    """Merge TMDB discover results for every service, keyed by TMDB id."""
    merged: dict[int, dict] = {}
    ok_services = 0
    min_votes = cfg.tv.min_tmdb_vote_count if kind == "tv" else cfg.sync.min_tmdb_vote_count
    for service in services:
        key = (f"{cfg.region}-{service.slug}-{'-'.join(map(str, service.provider_ids))}"
               f"-{'-'.join(cfg.sync.monetization_types)}")
        cached = None if full else cache.load_discovery(key)
        if cached and is_fresh(cached.get("fetched_at"), cfg.sync.cache_days_providers):
            results = cached.get("results") or []
            log.info("%s: %d titles (discovery cache)", service.name, len(results))
        else:
            try:
                results = []
                for item in tmdb.discover_flatrate(cfg.region, service.provider_ids, min_votes,
                                                   cfg.sync.max_pages_per_service, kind=kind,
                                                   monetization_types=cfg.sync.monetization_types):
                    results.append({"id": item.get("id"), "title": item.get("title") or item.get("name"),
                                    "popularity": item.get("popularity"),
                                    "vote_count": item.get("vote_count")})
                cache.save_discovery(key, results)
                log.info("%s: %d titles discovered on TMDB", service.name, len(results))
            except TMDBError as exc:
                msg = f"discover {service.name}: {exc}"
                log.error(msg)
                summary.failures.append(msg)
                continue
        ok_services += 1
        for item in results:
            tmdb_id = item.get("id")
            if not tmdb_id:
                continue
            entry = merged.setdefault(int(tmdb_id), {"popularity": item.get("popularity") or 0,
                                                     "title": item.get("title") or "",
                                                     "discovered_via": []})
            entry["discovered_via"].append(service.name)
    if services and ok_services == 0:
        raise TMDBError("discovery failed for every service; aborting")
    summary.discovered = len(merged)
    return merged


# ---------------------------------------------------------------------------
# Step 2: details
# ---------------------------------------------------------------------------
def ensure_details(tmdb: TMDBClient, cache: MovieCache, cfg: Config, tmdb_id: int, full: bool,
                   summary: SyncSummary, kind: str = "movie") -> dict | None:
    """Return the cache entry with fresh TMDB details, or None if the movie no longer exists."""
    entry = cache.load(tmdb_id)
    # Series cached before episode dates were kept are fetched again, whatever their age.
    current = kind != "tv" or "last_air_date" in (entry.get("details") or {})
    if (not full and entry.get("details") and current
            and is_fresh(entry.get("details_fetched_at"), cfg.sync.cache_days_providers)):
        summary.details_cached += 1
        return entry
    raw = tmdb.details(kind, tmdb_id)
    summary.details_fetched += 1
    if raw is None:
        entry["details"] = None
        entry["details_fetched_at"] = now_iso()
        cache.save(tmdb_id, entry)
        return None
    entry["details"] = normalize_details(raw, cfg.region, kind, cfg.sync.monetization_types)
    entry["details_fetched_at"] = now_iso()
    cache.save(tmdb_id, entry)
    return entry


# ---------------------------------------------------------------------------
# Step 3: Rotten Tomatoes scores
# ---------------------------------------------------------------------------
def resolve_scores(details: dict, omdb: OMDbClient | None, rt: RottenTomatoesClient | None,
                   omdb_cached: dict | None = None) -> tuple[RTScores, dict | None]:
    """Find the RT page (OMDb tomatoURL, then RT search) and scrape it. Never raises."""
    title, year, imdb_id = details.get("title") or "", details.get("year"), details.get("imdb_id")
    kind = details.get("kind") or "movie"
    omdb_info = omdb_cached
    if omdb_info is None and omdb is not None and omdb.enabled and imdb_id:
        raw = omdb.lookup(imdb_id)
        if raw is not None:
            omdb_info = {"rt_url": extract_rt_url(raw), "critic_score": extract_rt_critic_score(raw),
                         "fetched_at": now_iso()}
    fallback_critic = (omdb_info or {}).get("critic_score")
    url = normalize_rt_url((omdb_info or {}).get("rt_url"), kind)
    from_omdb = bool(url) and not (omdb_info or {}).get("_from_search")

    scores = RTScores(url=url, status=STATUS_NOT_FOUND)
    if rt is not None:
        try:
            if not url:
                url = rt.search(title, year, kind)
            if url:
                scores = rt.fetch_scores(url)
            else:
                scores = RTScores(status=STATUS_NOT_FOUND)
            # OMDb sometimes points at a same-named film's page (e.g. /m/runner_2026_2 for
            # /m/runner_2026). If its page has no scores, see whether RT search finds another.
            if from_omdb and not scores.has_scores() and scores.status != STATUS_ERROR:
                alt = rt.search(title, year, kind)
                if alt and alt != url:
                    alt_scores = rt.fetch_scores(alt)
                    if alt_scores.has_scores():
                        log.info("RT: %r: using %s from search instead of OMDb's %s", title, alt, url)
                        scores, fallback_critic = alt_scores, None
        except RTError as exc:
            scores = RTScores(url=url, status=STATUS_ERROR, error=str(exc))
        except Exception as exc:  # noqa: BLE001 - a single bad page must never stop the sync
            log.exception("unexpected error scraping RT for %r", title)
            scores = RTScores(url=url, status=STATUS_ERROR, error=f"{type(exc).__name__}: {exc}")

    if scores.critic_score is None and fallback_critic is not None:
        scores.critic_score = fallback_critic
        if scores.status != STATUS_ERROR:
            scores.status = STATUS_OK
    if scores.has_scores() and scores.status != STATUS_ERROR:
        scores.status = STATUS_OK
    if scores.critic_score is None:
        scores.certified_fresh = False
    return scores, omdb_info


def ensure_scores(entry: dict, cache: MovieCache, cfg: Config, omdb: OMDbClient | None,
                  rt: RottenTomatoesClient | None, full: bool, summary: SyncSummary) -> RTScores:
    tmdb_id = entry["tmdb_id"]
    cached = entry.get("rt")
    # Transient errors are always retried on the next run; other results honour the TTL.
    if cached and not full and cached.get("status") != STATUS_ERROR:
        if is_fresh(entry.get("rt_fetched_at"), cfg.sync.cache_days_scores):
            summary.scores_cached += 1
            return RTScores.from_dict(cached)

    omdb_cached = entry.get("omdb")
    if full or not (omdb_cached and is_fresh(omdb_cached.get("fetched_at"), cfg.sync.cache_days_scores)):
        omdb_cached = None
    # Keep a cached RT URL so a transient error does not force a new search.
    if omdb_cached is None and cached and cached.get("url") and cached.get("status") != STATUS_NOT_FOUND:
        # Only a URL that OMDb supplied is worth second-guessing with a search.
        omdb_url = normalize_rt_url((entry.get("omdb") or {}).get("rt_url"), entry["details"].get("kind"))
        omdb_cached = {"rt_url": cached["url"], "critic_score": None, "fetched_at": now_iso(), "_reused": True,
                       "_from_search": cached["url"] != omdb_url}

    scores, omdb_info = resolve_scores(entry["details"], omdb, rt, omdb_cached)
    summary.scores_fetched += 1
    entry["rt"] = scores.to_dict()
    entry["rt_fetched_at"] = now_iso()
    if omdb_info and not omdb_info.get("_reused"):
        entry["omdb"] = omdb_info
    cache.save(tmdb_id, entry)
    if scores.status == STATUS_ERROR:
        summary.failures.append(f"{entry['details'].get('title')} ({entry['details'].get('year')}): "
                                f"{scores.error or 'RT error'}")
    return scores


# ---------------------------------------------------------------------------
# Step 4: exact watch links (Watchmode, optional)
# ---------------------------------------------------------------------------
def ensure_watch_links(entry: dict, cache: MovieCache, cfg: Config, watchmode: WatchmodeClient | None,
                       carried: list[str], services: list[Service], full: bool,
                       summary: SyncSummary) -> dict:
    """{service: {"web": url, "ios": url}} for the services carrying this title, cached.

    For TV titles episode links are rewritten to the show page (or dropped) on the way out,
    so cached results benefit from rule fixes without a new lookup."""
    kind = entry["details"].get("kind") or "movie"

    def out(links: dict) -> dict:
        return links_for_kind({k: v for k, v in links.items() if k in carried}, kind)

    cached = entry.get("watch_links") or {}
    links = cached.get("links") or {}
    if watchmode is None or not watchmode.enabled:
        return out(links)
    missing = [s for s in carried if s not in links]
    fresh = not full and is_fresh(cached.get("fetched_at"), cfg.sync.cache_days_watch_links)
    if fresh and not missing:
        return out(links)
    if fresh and missing and cached.get("checked_services") and set(missing) <= set(cached["checked_services"]):
        return out(links)  # already looked, Watchmode had nothing

    details = entry["details"]
    sources = watchmode.sources(kind, details.get("tmdb_id"), details.get("imdb_id"), cfg.region)
    if sources is None:
        return out(links)
    summary.watch_links_fetched += 1
    include_free = "free" in cfg.sync.monetization_types
    new_links = map_sources_to_services(sources, services, cfg.region, include_free=include_free)
    entry["watch_links"] = {"links": new_links, "fetched_at": now_iso(), "checked_services": sorted(carried)}
    cache.save(entry["tmdb_id"], entry)
    return out(new_links)


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
def track_first_seen(entry: dict, carried: list[str], today: str) -> bool:
    """Record the first date each carrying service was seen for this title.

    Returns True if the entry changed (so the caller can persist it). Services the
    title is no longer on are forgotten, so a title that leaves and comes back
    counts as newly added again.
    """
    seen = dict(entry.get("services_first_seen") or {})
    updated = {name: seen.get(name) or today for name in carried}
    if updated != seen:
        entry["services_first_seen"] = updated
        return True
    return False


def build_movie(details: dict, services: list[str], scores: RTScores,
                first_seen: dict | None = None, watch_links: dict | None = None) -> dict:
    kind = details.get("kind") or "movie"
    watch_links = watch_links or {}
    added = {name: first_seen[name] for name in services if first_seen and first_seen.get(name)}
    tv_fields = {}
    if kind == "tv":
        tv_fields = {
            "seasons": details.get("seasons"),
            "episodes": details.get("episodes"),
            "end_year": details.get("end_year"),
            "status": details.get("status"),
            "last_air_date": details.get("last_air_date"),   # when the latest episode aired
            "last_episode": details.get("last_episode"),     # {air_date, season, episode, name, type}
            "next_episode": details.get("next_episode"),     # same shape, or None when none is scheduled
        }
    return {
        "kind": kind,
        "tmdb_id": details.get("tmdb_id"),
        "imdb_id": details.get("imdb_id"),
        "title": details.get("title"),
        "original_title": details.get("original_title"),
        "year": details.get("year"),
        "release_date": details.get("release_date"),
        "overview": details.get("overview"),
        "runtime": details.get("runtime"),
        **tv_fields,
        "genres": details.get("genres") or [],
        "poster": details.get("poster"),
        "poster_large": details.get("poster_large"),
        "backdrop": details.get("backdrop"),
        "trailer_youtube_key": details.get("trailer_youtube_key"),
        "tmdb_vote_average": details.get("tmdb_vote_average"),
        "tmdb_vote_count": details.get("tmdb_vote_count"),
        "services": services,
        "added": added,                                  # service -> first date seen there
        "added_at": min(added.values()) if added else None,
        "watch_urls": {k: v["web"] for k, v in watch_links.items() if v.get("web")},
        "watch_app_urls": {k: v["ios"] for k, v in watch_links.items() if v.get("ios")},
        **({"watch_url_levels": {k: v["level"] for k, v in watch_links.items() if v.get("level")}}
           if kind == "tv" else {}),
        "justwatch_link": details.get("justwatch_link"),
        "rt": {
            "url": scores.url,
            "status": scores.status,
            "critic_score": scores.critic_score,
            "critic_count": scores.critic_count,
            "certified_fresh": bool(scores.certified_fresh),
            "audience_score": scores.audience_score,
            "audience_count": scores.audience_count,
        },
    }


def merge_with_previous(new_movies: list[dict], previous: dict | None, synced: list[str]) -> list[dict]:
    """For a partial (--service) sync keep the previous output's other titles."""
    if not previous:
        return new_movies
    seen = {m["tmdb_id"] for m in new_movies}
    merged = list(new_movies)
    for m in previous.get("movies") or []:
        if m.get("tmdb_id") in seen:
            continue
        # A title that used to be on a synced service but was not rediscovered has left it.
        remaining = [s for s in (m.get("services") or []) if s not in synced]
        if not remaining:
            continue
        m = dict(m, services=remaining)
        merged.append(m)
    return merged


def run_sync(cfg: Config, tmdb: TMDBClient, omdb: OMDbClient | None, rt: RottenTomatoesClient | None,
             cache: MovieCache, *, full: bool = False, limit: int | None = None,
             only_services: list[Service] | None = None, previous: dict | None = None,
             progress_every: int = 25, kind: str = "movie",
             watchmode: WatchmodeClient | None = None) -> tuple[dict, SyncSummary]:
    """Run the pipeline for one `kind` ("movie" or "tv") and return (output, summary)."""
    summary = SyncSummary()
    enabled = cfg.enabled_services
    services = only_services or enabled
    discovered = discover(tmdb, cache, cfg, services, full, summary, kind)

    ordered = sorted(discovered.items(), key=lambda kv: -(kv[1].get("popularity") or 0))
    if limit is not None:
        ordered = ordered[:limit]
    total = len(ordered)
    log.info("processing %d titles", total)

    movies: list[dict] = []
    today = now_iso()[:10]
    for i, (tmdb_id, _info) in enumerate(ordered, 1):
        try:
            entry = ensure_details(tmdb, cache, cfg, tmdb_id, full, summary, kind)
        except TMDBError as exc:
            summary.failures.append(f"tmdb {tmdb_id}: {exc}")
            log.error("TMDB details for %s failed: %s", tmdb_id, exc)
            continue
        if entry is None or not entry.get("details"):
            summary.dropped_missing += 1
            continue
        details = entry["details"]
        carried = match_services(details.get("flatrate_provider_ids"), enabled)
        if not carried:
            summary.dropped_no_service += 1
            log.debug("dropping %r: flatrate providers %s match no enabled service",
                      details.get("title"), details.get("flatrate_provider_names"))
            continue
        if track_first_seen(entry, carried, today):
            cache.save(tmdb_id, entry)
        scores = ensure_scores(entry, cache, cfg, omdb, rt, full, summary)
        links = ensure_watch_links(entry, cache, cfg, watchmode, carried, enabled, full, summary)
        if links:
            if all(s in links for s in carried):
                summary.watch_links_complete += 1
            else:
                summary.watch_links_partial += 1
        movies.append(build_movie(details, carried, scores, entry.get("services_first_seen"), links))
        if progress_every and i % progress_every == 0:
            log.info("  %d/%d  %s (%s) -> %s", i, total, details.get("title"), details.get("year"),
                     scores.status)

    if only_services:
        movies = merge_with_previous(movies, previous, [s.name for s in only_services])

    for m in movies:
        for s in m["services"]:
            summary.per_service[s] += 1
        rt_info = m["rt"]
        summary.rt_status[rt_info["status"]] += 1
        if rt_info["critic_score"] is not None and rt_info["audience_score"] is not None:
            summary.both_scores += 1
        if rt_info["critic_score"] is not None or rt_info["audience_score"] is not None:
            summary.any_score += 1
    summary.kept = len(movies)
    if omdb is not None and omdb.enabled:
        summary.omdb_used_today = omdb.used_today
    if watchmode is not None and watchmode.enabled:
        summary.watchmode_used_this_month = watchmode.used_this_month

    added_dates = [d for m in movies for d in (m.get("added") or {}).values()]
    previous_since = (previous or {}).get("tracking_since")
    tracking_since = min([d for d in added_dates + [previous_since] if d] or [today])
    output = {
        "generated_at": now_iso(),
        "kind": kind,
        "region": cfg.region,
        "services": [s.name for s in enabled],
        # Availability is tracked by this app from its first sync; "added" dates equal to
        # this value mean "already there when tracking started".
        "tracking_since": tracking_since,
        "ui_defaults": {"min_critic_reviews": cfg.ui_defaults.min_critic_reviews,
                        "sort": cfg.ui_defaults.sort},
        "movies": movies,
    }
    return output, summary
