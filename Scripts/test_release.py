"""Offline release gates. Never create tags, drafts or credentials in tests."""
import json
import unittest
from unittest.mock import patch

import release


class ReleaseGateTests(unittest.TestCase):
    def test_only_the_original_public_repository_is_eligible(self):
        actual = dict(id=1515321137, full_name="marcusaure1ius/golos-app",
                      visibility="public", private=False, fork=False, archived=False, disabled=False)
        with patch.object(release, "run", return_value=json.dumps(actual)) as api:
            release.check_repository()
            api.assert_called_once_with("gh", "api", "repos/marcusaure1ius/golos-app")
        for diff in ({"id": 999}, {"full_name": "another/golos-app"}, {"visibility": "private"},
                     {"private": True}, {"fork": True}, {"archived": True}, {"disabled": True}):
            with self.subTest(change=diff), patch.object(release, "run", return_value=json.dumps({**actual, **diff})):
                with self.assertRaises(ValueError):
                    release.check_repository()

    def test_only_a_completed_push_check_from_the_same_repository_is_eligible(self):
        sha = "a"*40
        good = dict(path=".github/workflows/ci.yml", event="push", head_sha=sha,
                    repository={"id": 1515321137}, head_repository={"id": 1515321137},
                    status="completed", conclusion="success")
        release.check_ci([good], sha)
        for diff in ({"status": "queued"}, {"conclusion": "failure"}, {"conclusion": "skipped"},
                     {"event": "pull_request"}, {"path": ".github/workflows/other.yml"},
                     {"head_repository": {"id": 999}}, {"repository": {"id": 999}},
                     {"head_repository": None}, {"head_sha": "b"*40}):
            with self.subTest(change=diff), self.assertRaises(ValueError):
                release.check_ci([{**good, **diff}], sha)
        # A prior success must not hide a currently failing or cancelled run.
        with self.assertRaises(ValueError):
            release.check_ci([{**good, "conclusion": "cancelled"}, good], sha)
        with self.assertRaises(ValueError):
            release.check_ci([], sha)

    def test_wrong_commit_draft_channel_or_changed_asset_blocks_publication(self):
        sha = "b"*40
        tag = "v9.8.7"
        files = {release.ZIP: (17, "sha256:"+"1"*64), release.ZIP+".sig": (8, "sha256:"+"2"*64)}
        assets = [dict(name=name, size=size, digest=digest, state="uploaded")
                  for name, (size, digest) in files.items()]
        good = dict(tagName=tag, targetCommitish=sha, isDraft=True, isPrerelease=False,
                    body="Описание", assets=assets)

        def check(candidate):
            release.verify_remote(candidate, tag, sha, files, "Описание", True, False)

        check(good)
        for delta in ({"targetCommitish": "main"}, {"isDraft": False}, {"isPrerelease": True},
                      {"body": "Другая сборка"}, {"assets": assets[:1]}, {"assets": assets + assets[:1]}):
            with self.subTest(change=delta), self.assertRaises(ValueError):
                check({**good, **delta})
        for n in range(2):
            for delta in ({"size": 0}, {"digest": "sha256:"+"f"*64}, {"state": "open"}):
                damaged = list(assets)
                damaged[n] = {**damaged[n], **delta}
                with self.subTest(asset=n, change=delta), self.assertRaises(ValueError):
                    check({**good, "assets": damaged})


if __name__ == "__main__":
    unittest.main()
