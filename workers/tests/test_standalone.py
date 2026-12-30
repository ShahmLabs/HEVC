"""Standalone approvals must never admit torrent-owned or ambiguous episodes."""
import unittest
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import MediaQueue as queue


class StandaloneTest(unittest.TestCase):
    def setUp(self):
        self.path = queue.ROOT / "Final/TV Shows/Show/episode.mkv"
        self.approval = dict(path=str(self.path), tvdb=42, episode=15, file=7, sha256="A" * 64)
        self.identities = {self.path: [("sonarr", 8, 7, 42, 100, 1, 1, 2, 15, "Episode")]}
        self.checks = {self.path: ("Matched", "id", "vp9")}
        self.enterContext(patch.object(queue, "library_checks", return_value=self.checks))
        self.stat = self.enterContext(patch.object(Path, "stat", return_value=SimpleNamespace(st_nlink=1)))

    def rows(self, events=None, download=False, claim=False):
        data = dict(standalone=[self.approval], media=[])
        return list(queue.standalone_rows(data, self.identities, events or {},
                                          Counter({self.path: download}), Counter({self.path: claim})))

    def test_no_torrent_ownership(self):
        self.assertEqual(len(self.rows()), 1)
        self.assertFalse(self.rows(download=True))
        self.assertFalse(self.rows(claim=True))
        self.assertFalse(self.rows(events={8: [(1, 3, "import", {"downloadHash": "abc"})]}))
        self.stat.return_value.st_nlink = 2
        self.assertFalse(self.rows())

    def test_exact_approval_and_library_match(self):
        for key in ("file", "tvdb", "episode", "sha256"):
            with self.subTest(key=key), patch.dict(self.approval, {key: "changed"}):
                self.assertFalse(self.rows())
        self.checks[self.path] = ("Jellyfin provider mismatch", "id", "")
        self.assertFalse(self.rows())
