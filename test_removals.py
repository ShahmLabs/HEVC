"""Exercise removal decisions without a live service or filesystem mutations."""
import json
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import MediaQueue as queue


class RemovalTest(unittest.TestCase):
    def setUp(self):
        self.key = "a" * 40
        self.members = [dict(index=i, path=Path(f"pack/{i}.mkv"), size=10, priority=1, progress=1,
                             evidence="Current hard link", target=str(queue.ROOT / f"Final/TV Shows/Show/{i}.mkv"))
                        for i in range(2)]
        self.torrent = dict(category="sonarr", hash=self.key, tags="", files=self.members,
                            save_path="/data/Torrenting/Seerr/Complete/sonarr", added_on=1)
        self.rows = [[f"{self.key}/{i}", i, i, 42, ""] for i in range(2)]
        self.titles = {("sonarr", 42): "Show"}
        self.checks = {Path(m["target"]): ("Matched",) for m in self.members}
        self.records = {}
        self.data = dict(media=[dict(mediaType="tv", tvdbId=42, status=7, externalServiceId=None,
                                     jellyfinMediaId=None, openRequests=0)],
                         removals=[dict(message="[Sonarr] Removed series Show", timestamp="2026-01-02T00:00:00Z")])
        self.enterContext(patch.object(queue, "present", return_value=True))
        self.enterContext(patch.object(queue, "fingerprint", side_effect=lambda p: (1, int(p.stem), 10, 5, 2)))
        self.exists = self.enterContext(patch.object(queue.os.path, "lexists", return_value=False))
        self.stat = self.enterContext(patch.object(Path, "stat", return_value=SimpleNamespace(st_nlink=1)))
        self.clock = self.enterContext(patch.object(queue.time, "time", return_value=1767225600))
        self.assertFalse(self.review())
        self.clock.return_value += 172800
        self.titles.clear()
        for m in self.members:
            m.update(target="", evidence="No unique import")

    def review(self, ready=True):
        return queue.review_removal(self.torrent, self.rows, self.checks, self.titles,
                                    self.data, self.records, ready)

    def test_whole_pack_after_sharing_and_log_rotation(self):
        self.assertFalse(self.review(False))
        self.data["removals"].clear()
        self.assertTrue(self.review())
        self.members.pop()
        self.assertFalse(self.review())

    def test_requires_explicit_new_file_deletion(self):
        self.data["removals"][0]["timestamp"] = "2025-12-31T00:00:00Z"
        self.assertFalse(self.review())
        self.data["removals"].clear()
        self.assertFalse(self.review())

    def test_shared_path_changed_file_or_retained_link(self):
        self.members[1]["evidence"] = "Shared torrent path"
        self.assertFalse(self.review())
        self.members[1]["evidence"] = "No unique import"
        self.stat.return_value.st_nlink = 2
        self.assertFalse(self.review())
        self.stat.return_value.st_nlink = 1
        self.records[self.key]["stamps"][0][-1] += 1
        self.assertFalse(self.review())

    def test_new_request_or_owner_blocks_removal(self):
        self.data["media"][0]["openRequests"] = 1
        self.assertFalse(self.review())
        self.data["media"][0]["openRequests"] = 0
        self.titles["sonarr", 42] = "Show"
        self.assertFalse(self.review())

    def test_protect_pending_and_replacement_receipts(self):
        base = queue.ROOT / "HEVC/Rollback/Members" / self.key
        folder = base / "0"
        self.exists.side_effect = lambda p: p == base or "Staging" in p.parts
        self.assertFalse(self.review())
        self.exists.side_effect = lambda p: p == base
        receipt = dict(Status="LIBRARY_VERIFIED", LibraryVerifiedUtc="2026-01-01", Action="Keep original",
                       Backup=None, Member=dict(MemberKey=self.rows[0][0], Download=str(self.members[0]["path"]),
                                                Library=self.records[self.key]["paths"][0]),
                       StageSHA256="AA", OriginalHash="AA", OutputHash="AA")
        tree = {base: [folder], folder: [folder / "Commit.json", folder / "Stage"]}
        with patch.object(Path, "iterdir", lambda p: iter(tree[p])), \
                patch.object(Path, "resolve", lambda p, strict: p), \
                patch.object(Path, "read_bytes", lambda p: json.dumps(receipt).encode()), \
                patch.object(queue, "digest", return_value="aa"):
            self.assertTrue(self.review())
            receipt["Action"] = "Use encode"
            self.assertFalse(self.review())
            tree[base].append(base / "ArchiveIntent.json")
            self.assertFalse(self.review())
