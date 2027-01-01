"""Exercise release handover without credentials, network or real tags."""

from copy import deepcopy
import io
import os
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import publish


class PublishTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dist = Path(tmp.name)
        self.refs = {}
        self.releases = {}
        self.failure = None
        self.sequence = 0
        self.enterContext(patch.object(publish, "api", self.api))
        self.enterContext(patch.dict(os.environ, GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1"))

    def api(self, path, method="GET", *, missing_ok=False, upload=None, **fields):
        if path.startswith("compare/"):
            base, head = path.split("/")[1].split("...")
            return {"status": "ahead" if head > base else "behind"}
        if path.startswith("git/"):
            tag = fields.get("ref", path).split("/")[-1]
            if method == "GET":
                return {"object": {"sha": self.refs[tag]}} if tag in self.refs else None
            if method == "DELETE":
                del self.refs[tag]
            else:
                if method == "POST":
                    self.assertNotIn(tag, self.refs)
                self.refs[tag] = fields["sha"]
            return
        if path == "releases":
            self.sequence += 1
            r = dict(fields, id=self.sequence, assets=[], upload_url=f"assets/{self.sequence}")
            self.releases[self.sequence] = r
            return deepcopy(r)
        if path.startswith("releases/tags/"):
            tag = path.split("/")[-1]
            return next((deepcopy(r) for r in self.releases.values()
                         if not r["draft"] and r["tag_name"] == tag), None)
        r = self.releases[int(path.split("/")[1])]
        if upload:
            self.assertTrue(r["draft"])
            if self.failure == "upload" and len(r["assets"]) == 3:
                raise IOError("upload failed")
            asset = dict(name=upload.name, size=upload.stat().st_size, state="uploaded",
                         digest="sha256:" + publish.digest(upload))
            if self.failure == "digest":
                asset["digest"] = "wrong"
            r["assets"].append(asset)
            return asset
        if method == "DELETE":
            self.assertTrue(r["draft"])
            del self.releases[r["id"]]
            return
        if method == "PATCH":
            if self.failure == "edit" and not r["draft"]:
                raise PermissionError("Cannot edit a release with different workflows")
            promote = r["draft"] and fields.get("draft") is False and r["id"] == self.sequence
            if promote and self.failure == "publish":
                raise IOError("publish failed")
            r.update(fields)
            if not r["draft"]:
                self.assertEqual(self.refs[r["tag_name"]], r["target_commitish"])
                self.assertEqual(len(r["assets"]), 6)
            if promote and self.failure == "response":
                raise IOError("lost response")
        return deepcopy(r)

    def push(self, sha, version=83, tag="rolling", bad=None):
        for name in publish.ARCHIVES:
            data = f"wstudio\ncommit {sha}\n".encode() if name != bad else b"wrong commit"
            member = name.split(".")[0] + "/BUILD.txt"
            if name.endswith(".zip"):
                with zipfile.ZipFile(self.dist / name, "w") as archive:
                    archive.writestr(member, data)
            else:
                with tarfile.open(self.dist / name, "w:gz") as archive:
                    item = tarfile.TarInfo(member)
                    item.size = len(data)
                    archive.addfile(item, io.BytesIO(data))
        publish.publish(self.dist, tag, sha, version, "wstudio")

    def test_roll_and_keep_only_last_build_of_previous_format(self):
        self.push("a")
        self.push("b")
        previous = publish.release("rolling")
        self.push("c", 84)
        self.push("d", 84)
        self.push("b")  # late rerun
        self.assertEqual(self.refs, {"format-83": "b", "rolling": "d"})
        self.assertEqual(publish.release("format-83")["assets"], previous["assets"])
        self.assertEqual(publish.release("rolling")["target_commitish"], "d")
        self.assertEqual(len(self.releases), 2)

    def test_release_target_can_be_a_branch_but_the_tag_must_match_the_build(self):
        self.push("a")
        self.releases[1]["target_commitish"] = "master"
        self.push("b")
        self.assertEqual(self.refs["rolling"], "b")

        self.refs["rolling"] = "c"
        with self.assertRaisesRegex(ValueError, "rolling tag"):
            self.push("d")
        self.assertEqual(publish.release("rolling")["target_commitish"], "b")

    def test_failure_leaves_previous_files_and_commit_together(self):
        self.push("a")
        old = publish.release("rolling")
        for version in (83, 84):
            for self.failure in ("upload", "digest", "edit", "publish"):
                with self.assertRaises((IOError, ValueError)):
                    self.push("b", version)
                self.assertEqual(self.refs["rolling"], "a")
                self.assertEqual(publish.release("rolling"), old)
                self.assertEqual(len(self.releases), 1)
        self.failure = "response"
        self.push("b", 84)
        self.assertEqual(publish.release("rolling")["target_commitish"], "b")

    def test_failed_format_bump_can_be_reverted_and_retried(self):
        self.push("a")
        self.failure = "publish"
        with self.assertRaises(IOError):
            self.push("b", 84)
        self.assertEqual(self.refs, {"rolling": "a"})
        self.failure = None
        self.push("c", 83)
        self.push("d", 84)
        self.assertEqual(self.refs, {"rolling": "d", "format-83": "c"})

    def test_failed_format_bump_keeps_an_existing_tag(self):
        self.push("a")
        self.refs["format-83"] = "a"
        self.failure = "publish"
        with self.assertRaises(IOError):
            self.push("b", 84)
        self.assertEqual(self.refs, {"rolling": "a", "format-83": "a"})

    def test_failed_first_switch_does_not_leave_an_empty_release(self):
        self.failure = "publish"
        with self.assertRaises(IOError):
            self.push("a")
        self.assertEqual(self.refs, {})
        self.assertEqual(self.releases, {})

    def test_incomplete_or_conflicting_archive_prevents_format_change(self):
        self.push("a")
        self.refs["format-83"] = "elsewhere"
        with self.assertRaisesRegex(ValueError, "different commit"):
            self.push("b", 84)
        self.assertEqual(self.refs, {"rolling": "a", "format-83": "elsewhere"})
        self.releases[1]["assets"].pop()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            self.push("b", 84)
        self.assertEqual(publish.release("rolling")["target_commitish"], "a")

    def test_wrong_archive_never_reaches_github(self):
        with self.assertRaisesRegex(ValueError, "different build"):
            self.push("a", bad=publish.ARCHIVES[-1])
        self.assertEqual(self.sequence, 0)

    def test_numbered_tag_never_moves_rolling(self):
        self.refs["v1.0.0"] = "a"
        self.push("a", tag="v1.0.0")
        with self.assertRaises(ValueError):
            self.push("a", tag="v1.0.0")
        self.assertEqual(self.refs, {"v1.0.0": "a"})


if __name__ == "__main__":
    unittest.main()
