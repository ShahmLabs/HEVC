"""Inspect media ownership and HEVC readiness, one row per torrent member.

Name: MediaQueue.py
Component: HEVC
Summary: Resolve qBittorrent members against Sonarr, Radarr and Seerr.
Description: Require unique import evidence, current library membership and matching files. Hold a whole torrent when any member is unresolved.
Maintainer: HomeLab
Execution: Manual child process
Trigger: Get-MediaQueue.ps1
Parameters: checkLibrary defaults to false and checks Jellyfin and Seerr records. Optional verifyDuplicates input defaults to false and enables sequential SHA-256 comparisons.
Dependencies: Python 3.13 standard library and local ARR and Jellyfin databases
Permissions: Read access to the ARR databases and media volume
Inputs: UTF-8 JSON from the PowerShell collector on stdin
Outputs: CSV with hash/index member keys, category-scoped ARR IDs and ownership holds. Never deletion instructions.
Logging: Exceptions on stderr
ExitCodes: 0 on complete inventory, nonzero on failure
SideEffects: recordLinks atomically saves verified torrent ownership during cleanup.
Recovery: Refresh the inventory after resolving inconsistent metadata.
Example: Run Get-MediaQueue.ps1 from PowerShell.
"""
import csv
import hashlib
import json
import math
import os
import re
import sqlite3
import sys
import time
import tempfile
from collections import Counter, defaultdict
from contextlib import closing, contextmanager
from datetime import datetime, timezone
from functools import cache
from pathlib import Path, PurePosixPath

ROOT = Path("F:/Media")
VIDEO = {".mkv", ".mp4", ".avi", ".m4v", ".webm"}


def local(path):
    if not path.startswith("/data/") or "\\" in path or ":" in path:
        raise ValueError("Unrecognized container path")
    parts = PurePosixPath(path).relative_to("/data").parts
    if not parts or ".." in parts:
        raise ValueError("Invalid path component")
    return ROOT.joinpath(*parts)


def historical(path):
    return migrated_path(local(path))


def migrated_path(old):
    for folder, new in (("Downloads/Complete", "Torrenting/Seerr/Complete"),
                        ("Movies", "Final/Movies"), ("TV Shows", "Final/TV Shows")):
        if old.is_relative_to(ROOT / folder):
            return ROOT / new / old.relative_to(ROOT / folder)
    return old


def present(p, size):
    try:
        return (p.is_file() and p.resolve(strict=True) == p
                and p.stat().st_size == size and size > 0)
    except OSError:
        return False


def available(media):
    states = defaultdict(list)
    for row in media:
        kind = row["mediaType"]
        identifier = row["tvdbId"] if kind == "tv" else row["tmdbId"]
        if identifier:
            states[kind, identifier].append(row["status"])
    return {key for key, values in states.items() if values == [5]}


def check_library(conn, final, identity, media):
    app, owner, file_id, external, size, title_id, season, number, episode_id, episode_title = identity
    movie = app == "radarr"
    if not present(final, size):
        return "ARR file size mismatch", "", ""
    items = conn.execute("""SELECT Id, Type, SeriesId, ParentIndexNumber, IndexNumber, Size, DateModified, Name
                            FROM BaseItems WHERE Path=? COLLATE NOCASE AND IsVirtualItem=0""",
                         (str(final),)).fetchall()
    if len(items) != 1:
        return "Jellyfin item absent or ambiguous", "", ""
    item, kind, series, jf_season, jf_number, jf_size, modified, name = items[0]
    if jf_size != size or not modified or abs(datetime.fromisoformat(modified).replace(
            tzinfo=timezone.utc).timestamp() - final.stat().st_mtime) > 0.001:
        return "Jellyfin file metadata stale", item, ""
    if not kind.endswith(".Movies.Movie" if movie else ".TV.Episode"):
        return "Jellyfin type mismatch", item, ""
    if not movie and (not series or not episode_id or (season, number) != (jf_season, jf_number)):
        return "Jellyfin episode mismatch", item, ""
    provider = "Tmdb" if movie else "Tvdb"
    title = item if movie else series
    result = "Matched"
    expected_ids = [(title, external)] if movie else [(title, external), (item, episode_id)]
    for key, expected in expected_ids:
        ids = conn.execute("SELECT ProviderValue FROM BaseItemProviders WHERE ItemId=? AND ProviderId=?",
                           (key, provider)).fetchall()
        if not movie and key == item and not ids:
            count, = conn.execute("""SELECT count(*) FROM BaseItems WHERE SeriesId=? AND ParentIndexNumber=?
                                     AND IndexNumber=? AND Type=? AND IsVirtualItem=0""",
                                  (series, season, number, kind)).fetchone()
            if count != 1 or not episode_title or (name or "").casefold() != episode_title.casefold():
                return "Jellyfin episode identity unresolved", item, ""
            result = "Matched by series, numbering and title"
            continue
        if ids != [(str(expected),)]:
            return "Jellyfin provider mismatch", item, ""
    streams = conn.execute("""SELECT Codec FROM MediaStreamInfos
                              WHERE ItemId=? AND StreamType=1 AND IsExternal=0""", (item,)).fetchall()
    if len(streams) != 1 or not streams[0][0]:
        return "Jellyfin video missing or ambiguous", item, ""
    key = ("movie" if movie else "tv", external)
    entries = media.get(key, [])
    if len(entries) != 1 or entries[0]["status"] != 5:
        return "Seerr unavailable or ambiguous", item, ""
    entry = entries[0]
    if (entry["externalServiceId"] != title_id
            or (entry["jellyfinMediaId"] or "").replace("-", "").lower() != title.replace("-", "").lower()):
        return "Seerr library link mismatch", item, ""
    # Seerr omits specials from season requests. Require an exact episode provider match instead.
    special = season == 0 and entry.get("hasSpecials") == 0 and result == "Matched"
    if entry["openRequests"] or (not movie and not special and entry["seasons"].count(season) != 1):
        return "Seerr request or season unresolved", item, ""
    return result, item, streams[0][0]


def library_checks(claims, identities, entries):
    media = defaultdict(list)
    for row in entries:
        movie = row["mediaType"] == "movie"
        media[row["mediaType"], row["tmdbId" if movie else "tvdbId"]].append(row)
    db = Path("D:/Services/Jellyfin/Data/data/jellyfin.db")
    with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True, timeout=3)) as conn:
        conn.execute("PRAGMA query_only=ON")
        conn.execute("PRAGMA cache_size=-2048")
        conn.execute("BEGIN")
        return {path: check_library(conn, path, identities[path][0], media)
                for path in claims if len(identities[path]) == 1}


@contextmanager
def arr_snapshot(db):
    # Windows SQLite cannot coordinate WAL locks with the Linux container.
    # Open only a stable private copy, letting SQLite rebuild its shared index.
    wal = db.with_name(db.name + "-wal")
    def read_pair():
        main = db.read_bytes()
        try:
            return main, wal.read_bytes()
        except FileNotFoundError:
            return main, b""

    for _ in range(3):
        main, log = read_pair()
        if (main, log) == read_pair():
            break
    else:
        raise RuntimeError(f"{db.name} changed during snapshot")
    with tempfile.TemporaryDirectory() as folder:
        target = Path(folder) / db.name
        target.write_bytes(main)
        if log:
            (Path(folder) / wal.name).write_bytes(log)
        with closing(sqlite3.connect(target)) as conn:
            conn.execute("PRAGMA query_only=ON")
            if conn.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise RuntimeError(f"{db.name} snapshot failed integrity check")
            yield conn


def library(app, identities, titles):
    movie = app == "radarr"
    db = Path("D:/Docker/Volumes") / app / (app + ".db")
    imports = defaultdict(list)
    events = defaultdict(list)
    current = {}
    with arr_snapshot(db) as conn:
        conn.execute("PRAGMA cache_size=-2048")
        conn.execute("BEGIN")
        lookup = ("SELECT mm.TmdbId,mm.Title FROM Movies m JOIN MovieMetadata mm ON m.MovieMetadataId=mm.Id"
                  if movie else "SELECT TvdbId,Title FROM Series")
        for external, name in conn.execute(lookup):
            titles[app, external] = name
        sql = """SELECT m.Id, mm.TmdbId, m.Path, f.Id, f.RelativePath, f.Size, m.Id, NULL, NULL, NULL, NULL
                 FROM Movies m JOIN MovieMetadata mm ON m.MovieMetadataId=mm.Id
                 JOIN MovieFiles f ON m.MovieFileId=f.Id AND f.MovieId=m.Id""" if movie else """
                 SELECT e.Id, s.TvdbId, s.Path, f.Id, f.RelativePath, f.Size,
                        s.Id, e.SeasonNumber, e.EpisodeNumber, e.TvdbId, e.Title
                 FROM Episodes e JOIN Series s ON e.SeriesId=s.Id
                 JOIN EpisodeFiles f ON e.EpisodeFileId=f.Id AND f.SeriesId=s.Id"""
        for owner, external, folder, file_id, name, size, title, season, number, episode, episode_title in conn.execute(sql):
            path = local(folder.rstrip("/") + "/" + name)
            if not path.is_relative_to(local(folder)):
                raise ValueError("File outside title folder")
            identities[path].append((app, owner, file_id, external, size, title, season, number, episode, episode_title))
            current[owner] = (("movie" if movie else "tv", external), file_id, path, size)
        key = "MovieId" if movie else "EpisodeId"
        for event, owner, kind, digest, title, raw in conn.execute(
                f"SELECT Id,{key},EventType,DownloadId,SourceTitle,Data FROM History "
                "WHERE EventType IN (3,5) ORDER BY Id"):
            info = json.loads(raw)
            info["downloadHash"] = (digest or "").lower()
            events[owner].append((event, kind, title, info))
            source = info.get("droppedPath", "")
            if kind == 3 and digest and source.startswith("/data/"):
                imports[digest.lower(), historical(source)].append((owner, event, info))
    return imports, events, current


@cache
def processing_history():
    latest = {}
    with Path("D:/Services/HEVC/State/ProcessingHistory.jsonl").open(encoding="utf-8-sig") as stream:
        for line in stream:
            if line.strip():
                record = json.loads(line)
                latest[record["Key"]] = record
    return latest


def recorded_encode(info, size):
    fid = int(info["fileId"])
    root = ROOT / "HEVC"
    receipts = list((root / "Rollback/Automated-HEVC" / str(fid)).glob("commit-*.json"))
    manifest = root / "Staging" / str(fid) / "Result.json"
    if len(receipts) != 1 or not manifest.is_file():
        return False
    result, commit = (json.loads(p.read_text(encoding="utf-8-sig")) for p in (manifest, receipts[0]))
    source = local(info["importedPath"])
    original = result["SourceSHA256"]
    encoded = result["EncodedSHA256"]
    key = f"{fid}|{original}|{str(source).lower()}"
    history = processing_history().get(key)
    return bool(history and history["Status"] == commit["Status"] == "COMMITTED"
                and commit.get("SonarrVerifiedUtc") and result["Status"] == "VALIDATED_STAGED_ONLY"
                and all(int(r["EpisodeFileId"]) == fid for r in (history, result, commit))
                and key == result["HistoryKey"] == commit["HistoryKey"]
                and all(Path(p) == source for p in (history["Source"], result["Original"], commit["Library"]))
                and info["downloadHash"] == history["TorrentHash"].lower() == result["TorrentHash"].lower()
                and info["downloadHash"] and re.fullmatch("[0-9A-Fa-f]{64}", original)
                and original == history["SourceSHA256"] == result["OriginalSHA256"] == commit["OriginalHash"]
                and re.fullmatch("[0-9A-Fa-f]{64}", encoded) and encoded == commit["EncodedHash"]
                and encoded != original and result["EncodedBytes"] == size and 0 < size < int(info["size"])
                and result["MatchedFrames"] > 0 and result["VMAF"] == commit["VMAF"]
                and result["SavingsPct"] == commit["SavingsPct"])


def archive_state(torrent):
    """Recover the original ARR category only for a locally recorded, disabled archive."""
    if "HEVCArchived" not in [tag.strip() for tag in (torrent["tags"] or "").split(",")]:
        return
    if (torrent["category"] or torrent["state"] not in ("stoppedUP", "stoppedDL", "missingFiles")
            or torrent["auto_tmm"] or torrent["force_start"] or any(m["priority"] != 0 for m in torrent["files"])):
        return
    directory = ROOT / "HEVC/Rollback/Members" / torrent["hash"].lower()
    for state in ("Confirmed", "Intent"):
        marker = directory / ("Archive" + state + ".json")
        if not marker.exists():
            continue
        if marker.resolve(strict=True) != marker or marker.stat().st_nlink != 1:
            return
        doc = json.loads(marker.read_text(encoding="utf-8-sig"))
        if (doc["Hash"] == torrent["hash"].lower() and doc["Category"] in ("sonarr", "radarr")
                and sorted(doc["Indices"]) == sorted(m["index"] for m in torrent["files"])):
            torrent["archive"] = state
            torrent["category"] = doc["Category"]
        return


def disposition(t, member, path, dbs, seerr, ownership):
    if not t.get("archive") and "HEVCArchived" in [tag.strip() for tag in (t["tags"] or "").split(",")]:
        return "Archived" if member["priority"] == 0 and not path.exists() and not t["category"] and t["state"] in ("stoppedUP", "stoppedDL", "missingFiles") else "Check archive", ""
    if ownership[path] != 1:
        return "Shared torrent path", ""
    removed = t.get("archive") and not path.exists() and not path.is_symlink()
    if not removed and not present(path, member["size"]):
        return "Missing or changed download", ""
    if path.suffix.lower() not in VIDEO:
        return "Extra file", ""
    app = t["category"]
    if app not in dbs:
        return "Unmanaged category", ""
    allowed = (ROOT / "Torrenting/Seerr/Complete" / app,)
    if not any(path.is_relative_to(folder) for folder in allowed):
        return "Unexpected download root", ""
    imports, events, current = dbs[app]
    links = imports[t["hash"].lower(), path]
    if len(links) != 1:
        return "No unique import", ""
    owner, event, info = links[0]
    if owner not in current or int(info.get("size") or 0) != member["size"]:
        return "Import size or owner mismatch", ""
    external, file_id, final, size = current[owner]
    folder = "TV Shows" if app == "sonarr" else "Movies"
    if not (final.is_relative_to(ROOT / "Final" / folder)):
        return "Unexpected library root", ""
    if not present(final, size):
        return "Missing or changed library", str(final)
    if external not in seerr:
        return "Seerr availability unresolved", str(final)
    if int(info["fileId"]) == file_id:
        if historical(info["importedPath"]) != final:
            return "Current import path mismatch", str(final)
        if removed:
            return "Archived", str(final)
        if not path.samefile(final):
            return "Distinct copy", str(final)
        if path == final or path.stat().st_nlink != 2:
            return "Unexpected library links", str(final)
        return "Current hard link", str(final)
    later = [(kind, title, data) for eid, kind, title, data in events[owner] if eid > event]
    if not later or len(later) % 2:
        return "Complex replacement history", str(final)
    seen = {int(info["fileId"])}
    for i in range(0, len(later), 2):
        (delete, removed, detail), (new, _, replacement) = later[i:i+2]
        if (delete, new) != (5, 3):
            return "Complex replacement history", str(final)
        removed_size = int(detail.get("size") or 0)
        if (detail.get("reason") != "Upgrade" or historical(removed) != historical(info["importedPath"])
                or int(replacement["fileId"]) in seen or removed_size <= 0
                or (removed_size != int(info["size"])
                    and not (app == "sonarr" and recorded_encode(info, removed_size)))):
            return "Unverified replacement", str(final)
        seen.add(int(replacement["fileId"]))
        info = replacement
    if (int(info["fileId"]) != file_id or historical(info["importedPath"]) != final
            or int(info["size"]) != size):
        return "Unverified replacement", str(final)
    return "Upgrade recorded", str(final)


def fingerprint(path):
    st = path.stat()
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_nlink


def digest(path):
    with path.open("rb", buffering=0) as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def storage(member, ownership, by_size):
    path, size = member["path"], member["size"]
    if member["progress"] != 1 or not present(path, size):
        return "", 0, "", ""
    before = fingerprint(path)
    links = before[-1]
    if links != 1 or ownership[path] != 1:
        return links, 0, "", ""
    candidates = by_size.get(size, ()) if path.suffix.lower() in VIDEO else ()
    checksum = ""
    matches = []
    for final in candidates:
        if not present(final, size) or path.samefile(final):
            continue
        other = fingerprint(final)
        checksum = checksum or digest(path)
        if digest(final) == checksum:
            matches.append((final, other))
        if fingerprint(final) != other or fingerprint(path) != before:
            raise RuntimeError("A file changed during duplicate verification")
    # Content alone cannot establish torrent ownership, episode mapping or removal eligibility.
    if len(matches) == 1:
        target, stamp = matches[0]
        member["duplicate_pair"] = (before, stamp)
        return links, size, str(target), checksum
    return links, size, "", ""


def member_identity(row):
    row = dict(row, Download=migrated_path(Path(row["Download"])), Library=migrated_path(Path(row["Library"])))
    return tuple(str(row[k]) for k in ("MemberKey", "Category", "ArrOwnerId", "ArrFileId",
                                       "SeerrExternalId", "Download", "Library", "Bytes"))


def member_progress(torrent, members, checks):
    """Use verified receipts to skip prior members. Never authorize removal from metadata."""
    digest_id = torrent["hash"].lower()
    base = ROOT / "HEVC/Rollback/Members" / digest_id
    if not base.exists():
        return {}
    result = {}
    identities = {}
    for member, (key, owner, file_id, external, _) in zip(torrent["files"], members, strict=True):
        identities[key] = tuple(map(str, (key, torrent["category"], owner, file_id, external,
                                          member["path"], member["target"], member["size"])))
    for member in torrent["files"]:
        key = f"{digest_id}/{member['index']}"
        directory = base / str(member["index"])
        if not directory.exists():
            continue
        result[key] = "Review"
        try:
            receipt_path = directory / "Commit.json"
            stage_path = directory / "Stage/Member.json"
            if (receipt_path.resolve(strict=True) != receipt_path or stage_path.resolve(strict=True) != stage_path
                    or receipt_path.stat().st_nlink != 1 or stage_path.stat().st_nlink != 1):
                continue
            receipt = json.loads(receipt_path.read_text(encoding="utf-8-sig"))
            if (receipt["Status"] != "LIBRARY_VERIFIED"
                    or receipt["StageSHA256"].lower() != digest(stage_path)):
                continue
            stage = json.loads(stage_path.read_text(encoding="utf-8-sig"))
            final = Path(member["target"])
            check, jellyfin_id, _ = checks[final]
            if (stage["Status"] != "STAGED_ONLY" or not check.startswith("Matched")
                    or receipt["JellyfinId"] != jellyfin_id or not receipt["LibraryVerifiedUtc"]
                    or member_identity(receipt["Member"]) != identities[key]
                    or member_identity(stage["Member"]) != identities[key]
                    or len(stage["Group"]) != len(identities)
                    or {row["MemberKey"]: member_identity(row) for row in stage["Group"]} != identities
                    or receipt["Action"] != stage["Action"]
                    or receipt["OutputHash"] != stage["OutputSHA256"]
                    or receipt["OriginalHash"] != stage["SourceSHA256"]):
                continue
            source = member["path"]
            retired = receipt.get("Retirement")
            if retired and (retired["State"] != "CONFIRMED" or not retired["ConfirmedUtc"]
                            or receipt["Action"] == "Keep original"):
                continue
            archived = member["evidence"] == "Archived" and torrent.get("archive")
            if archived:
                if final.stat().st_nlink != 1:
                    continue
            elif source.stat().st_nlink != (1 if retired else 2):
                continue
            if receipt["Action"] == "Keep original":
                if ((not archived and member["evidence"] != "Current hard link") or receipt["Backup"]
                        or receipt["OriginalHash"] != receipt["OutputHash"]):
                    continue
            else:
                backup = directory / "Original.mkv"
                if (receipt["Action"] not in ("Use encode", "Use remux")
                        or (not archived and member["evidence"] != "Distinct copy") or final.stat().st_nlink != 1
                        or Path(receipt["Backup"]) != backup):
                    continue
                if retired:
                    if backup.exists() or backup.is_symlink():
                        continue
                elif archived:
                    if backup.resolve(strict=True) != backup or backup.stat().st_nlink != 1:
                        continue
                    source = backup
                elif backup.resolve(strict=True) != backup or not backup.samefile(source):
                    continue
            for file, field in ((source, "Source"), (final, "Output")):
                if archived and field == "Source" and (retired or receipt["Action"] == "Keep original"):
                    continue
                stat = file.stat()
                if (stat.st_size != receipt[field + "Bytes"]
                        or stat.st_mtime_ns // 100 + 621355968000000000 != receipt[field + "Ticks"]):
                    break
            else:
                result[key] = "Verified"
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return result


def removal_receipts_safe(key, members, paths):
    # A title can be deleted between verified keep-original members of a pack.
    # Never release a pending stage, backup, archive transaction or replacement.
    if os.path.lexists(ROOT / "HEVC/Staging/Members" / key):
        return False
    base = ROOT / "HEVC/Rollback/Members" / key
    if not os.path.lexists(base):
        return True
    expected = {str(m["index"]): (m, path) for m, path in zip(members, paths, strict=True)}
    try:
        if base.resolve(strict=True) != base:
            return False
        for directory in base.iterdir():
            if directory.name not in expected or directory.resolve(strict=True) != directory:
                return False
            m, library = expected[directory.name]
            if {p.name for p in directory.iterdir()} != {"Commit.json", "Stage"}:
                return False
            receipt, stage = directory / "Commit.json", directory / "Stage/Member.json"
            if any(p.resolve(strict=True) != p or p.stat().st_nlink != 1 for p in (receipt, stage)):
                return False
            r = json.loads(receipt.read_bytes())
            if (r["Status"] != "LIBRARY_VERIFIED" or not r["LibraryVerifiedUtc"]
                    or r["Action"] != "Keep original" or r["Backup"] or "Retirement" in r
                    or r["Member"]["MemberKey"] != f"{key}/{directory.name}"
                    or migrated_path(Path(r["Member"]["Download"])) != m["path"]
                    or migrated_path(Path(r["Member"]["Library"])) != library
                    or r["StageSHA256"].lower() != digest(stage)
                    or not (r["OutputHash"] == r["OriginalHash"] == digest(m["path"]).upper())):
                return False
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False
    return True


def review_removal(t, rows, checks, titles, data, records, ready):
    # Only previously verified, all-video hardlinks qualify. Never infer intent from missing files.
    app, key = t["category"], t["hash"]
    if (app not in ("sonarr", "radarr") or t["tags"] or not re.fullmatch("[a-f0-9]{40}", key)
            or t["save_path"] != "/data/Torrenting/Seerr/Complete/" + app):
        return False
    members = t["files"]
    if any(not present(m["path"], m["size"]) or m["progress"] != 1 or not m["priority"]
           or m["evidence"] == "Shared torrent path" for m in members):
        return False
    stamps = [[m["index"], str(m["path"]), *fingerprint(m["path"])[:-1]] for m in members]
    ids = {r[3] for r in rows}
    if (len(ids) == 1 and all(not r[-1] for r in rows)
            and all(m["evidence"] == "Current hard link"
                    and checks.get(Path(m["target"]), ("",))[0].startswith("Matched") for m in members)):
        external = ids.pop()
        if sum(a == app and name == titles[app, external] for (a, _), name in titles.items()) != 1:
            records.pop(key, None)
            return False
        records[key] = dict(app=app, external=external, title=titles[app, external], stamps=stamps,
                            paths=[m["target"] for m in members], added=t["added_on"], seen=time.time())
        return False
    prior = records.get(key)
    if (not prior or prior["app"] != app or prior["added"] != t["added_on"]
            or len(prior["paths"]) != len(members) or stamps != prior["stamps"]
            or any(r[-1] for r in rows) or any(m["target"] for m in members)):
        return False
    movie = app == "radarr"
    external = prior["external"]
    media = [m for m in data["media"] if m["mediaType"] == ("movie" if movie else "tv")
             and m["tmdbId" if movie else "tvdbId"] == external]
    paths = [Path(p) for p in prior["paths"]]
    folder = ROOT / "Final" / ("Movies" if movie else "TV Shows")
    if (len(media) != 1 or media[0]["status"] != 7 or media[0]["externalServiceId"] is not None
            or media[0]["openRequests"] or len(set(paths)) != len(paths)
            or any(not p.is_relative_to(folder) or ".." in p.parts for p in paths)
            or media[0]["jellyfinMediaId"] or (app, external) in titles
            or any(a == app and name == prior["title"] for (a, _), name in titles.items())
            or any(m["path"].suffix.lower() not in VIDEO for m in members)):
        return False
    message = ("[Radarr] Removed movie " if movie else "[Sonarr] Removed series ") + prior["title"]
    for event in data["removals"]:
        if (event["message"] == message and
                prior["seen"] < datetime.fromisoformat(event["timestamp"]).timestamp() <= time.time()):
            prior["removed"] = event["timestamp"]
    # Keep the explicit event while waiting for sharing or filesystem updates.
    return (ready and "removed" in prior
            and prior["seen"] < datetime.fromisoformat(prior["removed"]).timestamp() <= time.time()
            and all(not os.path.lexists(p) for p in paths)
            and all(m["path"].stat().st_nlink == 1 for m in members)
            and removal_receipts_safe(key, members, paths))


def standalone_rows(data, identities, events, ownership, claims):
    approved = {Path(item["path"]): item for item in data["standalone"]}
    if len(approved) != len(data["standalone"]) or len({a["file"] for a in approved.values()}) != len(approved):
        raise ValueError("Duplicate standalone approval")
    checks = library_checks(approved, identities, data["media"])
    for path, item in approved.items():
        if path not in checks or not path.is_relative_to(ROOT / "Final/TV Shows") or path.suffix.lower() != ".mkv":
            continue
        app, owner, file_id, tvdb, size, _, _, _, episode, _ = identities[path][0]
        status, jf, codec = checks[path]
        if (app != "sonarr" or (tvdb, episode, file_id) != (item["tvdb"], item["episode"], item["file"])
                or status != "Matched" or path.stat().st_nlink != 1 or ownership[path] or claims[path]
                or any(info["downloadHash"] for _, _, _, info in events.get(owner, []))
                or not re.fullmatch("[A-F0-9]{64}", item["sha256"])):
            continue
        yield app, owner, file_id, tvdb, path, size, jf, codec, item["sha256"]


def main():
    data = json.loads(sys.stdin.buffer.read().decode("utf-8-sig"))
    torrents = data["torrents"]
    seerr = available(data["media"])
    identities = defaultdict(list)
    titles = {}
    ledger = Path("D:/Services/HEVC/State/SeerrLinks.json")
    records = json.loads(ledger.read_text(encoding="utf-8")) if "removals" in data and ledger.exists() else {}
    dbs = {app: library(app, identities, titles) for app in ("sonarr", "radarr")}
    by_size = defaultdict(set)
    if data.get("verifyDuplicates") is True:
        for app, (_, _, current) in dbs.items():
            folder = "TV Shows" if app == "sonarr" else "Movies"
            for _, _, final, size in current.values():
                if final.is_relative_to(ROOT / "Final" / folder):
                    by_size[size].add(final)
    ownership = Counter()
    hashes = set()
    claims = Counter()
    for t in torrents:
        digest = t["hash"].lower()
        indices = [m["index"] for m in t["files"]]
        if (digest in hashes or not indices or len(set(indices)) != len(indices)
                or any(type(i) is not int or i < 0 for i in indices)):
            raise ValueError("Ambiguous torrent or member identifier")
        if data.get("checkLibrary") and re.fullmatch("[a-f0-9]{40}", digest):
            archive_state(t)
        hashes.add(digest)
        for member in t["files"]:
            if member["name"].startswith("/"):
                raise ValueError("Unexpected absolute member path")
            path = local(t["save_path"].rstrip("/") + "/" + member["name"])
            member["path"] = path
            ownership[path] += 1
    for t in torrents:
        for member in t["files"]:
            evidence, target = disposition(t, member, member["path"], dbs, seerr, ownership)
            member["evidence"] = evidence
            member["target"] = target
            if target:
                claims[Path(target)] += 1
    if "standalone" in data:
        sys.stdout.reconfigure(encoding="utf-8")
        out = csv.writer(sys.stdout, lineterminator="\n")
        out.writerow(["Category", "ArrOwnerId", "ArrFileId", "SeerrExternalId", "Library", "Bytes",
                      "JellyfinId", "JellyfinCodec", "SourceSHA256"])
        out.writerows(standalone_rows(data, identities, dbs["sonarr"][1], ownership, claims))
        return
    # Byte matches are evidence only. Keep them out of the ARR ownership and scheduling decisions.
    verify_duplicates = data.get("verifyDuplicates") is True
    review_paths = set(claims)
    for t in torrents:
        for member in t["files"]:
            member["storage"] = storage(member, ownership, by_size)
            if member["storage"][2]:
                review_paths.add(Path(member["storage"][2]))
    checks = library_checks(review_paths, identities, data["media"]) if data.get("checkLibrary") else {}
    sys.stdout.reconfigure(encoding="utf-8")
    out = csv.writer(sys.stdout, lineterminator="\n")
    duplicate_columns = ["DuplicateLibraryLinks", "OtherLibraryClaims", "DuplicateLibraryCheck"] if verify_duplicates else []
    out.writerow(["Hash", "Category", "Index", "Bytes", "Download", "Library", "Evidence", "TorrentDecision",
                  "QBitState", "LinkCount", "SingleLinkBytes", "IdenticalLibrary", "DuplicateSHA256",
                  "MemberKey", "ArrOwnerId", "ArrFileId", "SeerrExternalId", "OwnershipHold",
                  "SharingComplete", "LibraryCheck", "JellyfinId", "JellyfinCodec", "MemberProgress", *duplicate_columns])
    for t in torrents:
        age = time.time() - t["added_on"]
        ready = (t["state"] == "stoppedUP" and not t["auto_tmm"] and not t["force_start"]
                 and t["amount_left"] == 0 and t["progress"] == 1
                 and t["added_on"] > 0 and age >= 0 and math.isfinite(t["ratio"])
                 and t["ratio"] >= 0 and (t["ratio"] >= 2 or age >= 14 * 86400))
        rows = []
        for m in t["files"]:
            target = m["target"]
            ids = ("", "", "")
            hold = ""
            if target:
                matches = identities[Path(target)]
                if len(matches) != 1 or matches[0][0] != t["category"]:
                    hold = "Ambiguous ARR owner"
                else:
                    ids = matches[0][1:4]
                if claims[Path(target)] > 1:
                    hold = "Multiple downloads reference library file"
            key = f"{t['hash'].lower()}/{m['index']}"
            rows.append([key, *ids, hold])
            ready &= m["priority"] > 0 and m["progress"] == 1
        progress = member_progress(t, rows, checks) if data.get("checkLibrary") else {}
        kinds = {m["evidence"] for m in t["files"]}
        remaining = [m["evidence"] for m, row in zip(t["files"], rows, strict=True)
                     if progress.get(row[0]) != "Verified"]
        if t.get("archive"):
            if remaining or any(row[-1] for row in rows):
                decision = "Hold for archive review"
            elif kinds == {"Archived"}:
                decision = "Archive " + t["archive"]
            elif t["archive"] == "Intent" and "Archived" not in kinds:
                decision = "Archive protected"
            else:
                decision = "Hold for archive review"
        elif kinds == {"Archived"}:
            decision = "Archived"
        elif not ready:
            decision = "Hold for sharing or selection"
        elif any(row[-1] for row in rows):
            decision = "Hold for ownership review"
        elif data.get("checkLibrary") and any(
                m["target"] and not checks.get(Path(m["target"]), ("",))[0].startswith("Matched")
                for m in t["files"]):
            decision = "Hold for library review"
        elif "Review" in progress.values():
            decision = "Hold for member review"
        elif not remaining:
            decision = "Verified group"
        elif set(remaining) == {"Current hard link"}:
            decision = "Inspect codecs"
        elif kinds == {"Upgrade recorded"}:
            decision = "Verify replacement media"
        else:
            decision = "Hold for review"
        if "removals" in data and review_removal(t, rows, checks, titles, data, records, ready):
            decision = "Confirmed Seerr removal"
        for identity, m in zip(rows, t["files"], strict=True):
            details = ["", "", ""] if verify_duplicates else []
            if m["storage"][2]:
                target = Path(m["storage"][2])
                source_stamp, library_stamp = m["duplicate_pair"]
                if fingerprint(m["path"]) != source_stamp or fingerprint(target) != library_stamp:
                    raise RuntimeError("A duplicate pair changed before reporting")
                other_claims = claims[target] - int(Path(m["target"]) == target)
                status = checks.get(target, ("Ambiguous ARR identity",))[0] if data.get("checkLibrary") else ""
                details = [library_stamp[-1], other_claims, status]
            out.writerow([t["hash"], t["category"], m["index"], m["size"], str(m["path"]),
                          m["target"], m["evidence"], decision, t["state"],
                          *m["storage"], *identity, int(ready),
                          *checks.get(Path(m["target"]), ("", "", "")), progress.get(identity[0], ""), *details])


    if data.get("recordLinks"):
        temp = ledger.with_suffix(".tmp")
        temp.write_text(json.dumps({k: v for k, v in records.items() if k in hashes}), encoding="utf-8")
        temp.replace(ledger)


if __name__ == "__main__":
    main()

