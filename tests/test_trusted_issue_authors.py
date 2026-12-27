"""Loop gate (acme-org/tracker#43): agents act only on issues the owner or the owner's apps filed.

`read_open_issues` is the one reader the loop, the new-issue sweep and the tick use, so a
stranger's issue dropped there never reaches the ranker, the placement prompt or a slot.
`research_done_reason` reads comments: a stranger's comment is not an instruction, so it
never decides that an issue is answered.

Runs under `python3 -m unittest tests.test_trusted_issue_authors`.
"""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "hooks" / "backlog-labels.py"
spec = importlib.util.spec_from_file_location("backlog_labels", SCRIPT)
bl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bl)

TRUSTED = {"deanjstone", "acme-org"}
SCOPE = {"deanjstone/config"}


def node(number, author, labels=()):
    return {
        "id": "I_{}".format(number), "number": number, "title": "Issue {}".format(number),
        "body": "", "url": "https://github.com/deanjstone/config/issues/{}".format(number),
        "state": "OPEN", "createdAt": "2026-12-01T00:00:00Z", "updatedAt": "2026-12-01T00:00:00Z",
        "issueType": None, "repository": {"nameWithOwner": "deanjstone/config"},
        "labels": {"nodes": [{"name": name} for name in labels]},
        "assignees": {"nodes": []}, "parent": None, "subIssuesSummary": None,
        "blockedBy": {"nodes": []},
        "author": {"login": author} if author is not None else None,
    }


class IsTrusted(unittest.TestCase):
    def test_owner_and_owner_app_are_trusted(self):
        self.assertTrue(bl.is_trusted("deanjstone", TRUSTED))
        self.assertTrue(bl.is_trusted("acme-org", TRUSTED))

    def test_comparison_ignores_case(self):
        self.assertTrue(bl.is_trusted("DeanJStone", TRUSTED))

    def test_stranger_is_not_trusted(self):
        self.assertFalse(bl.is_trusted("some-stranger", TRUSTED))

    def test_deleted_author_is_not_trusted(self):
        self.assertFalse(bl.is_trusted(None, TRUSTED))
        self.assertFalse(bl.is_trusted("", TRUSTED))

    def test_empty_list_trusts_nobody(self):
        self.assertFalse(bl.is_trusted("deanjstone", set()))


class LoadTrustedAuthors(unittest.TestCase):
    def test_reads_the_list_from_the_setting_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "trusted.json"
            path.write_text(json.dumps({"trusted_authors": ["Deanjstone", "acme-org"]}))
            self.assertEqual(bl.load_trusted_authors(path), {"deanjstone", "acme-org"})

    def test_missing_file_is_an_error_not_an_empty_list(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(bl.TrustedAuthorsError):
                bl.load_trusted_authors(Path(directory) / "absent.json")

    def test_a_file_without_the_list_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "trusted.json"
            path.write_text(json.dumps({"something_else": []}))
            with self.assertRaises(bl.TrustedAuthorsError):
                bl.load_trusted_authors(path)

    def test_the_shipped_setting_file_names_the_owner(self):
        self.assertIn("deanjstone", bl.load_trusted_authors())


class StrangersAreDroppedFromTheReader(unittest.TestCase):
    def read(self, nodes):
        with mock.patch.object(bl, "search_open_nodes", lambda scope: nodes):
            return bl.read_open_issues(SCOPE, trusted=TRUSTED)

    def test_stranger_issue_with_mode_afk_is_not_read(self):
        rows = self.read([node(1, "some-stranger", ["mode:afk", "wave:w1"])])
        self.assertEqual(rows, [])

    def test_owner_issue_is_read(self):
        rows = self.read([node(2, "deanjstone", ["mode:afk", "wave:w1"])])
        self.assertEqual([row["number"] for row in rows], [2])
        self.assertEqual(rows[0]["author"], "deanjstone")

    def test_owner_app_issue_is_read(self):
        rows = self.read([node(3, "acme-org", ["mode:afk"])])
        self.assertEqual([row["number"] for row in rows], [3])

    def test_deleted_author_issue_is_dropped(self):
        self.assertEqual(self.read([node(4, None, ["mode:afk"])]), [])

    def test_mixed_list_keeps_only_the_trusted_rows(self):
        rows = self.read([
            node(5, "some-stranger", ["mode:afk"]),
            node(6, "deanjstone", ["mode:afk"]),
            node(7, "another-stranger", ["mode:afk", "wave:w1"]),
        ])
        self.assertEqual([row["number"] for row in rows], [6])


class StrangerCommentsAreNotInstructions(unittest.TestCase):
    FINDINGS = "## Findings\n\nThe answer."

    def done_reason(self, author):
        row = {"repo": "deanjstone/config", "number": 9}
        comments = [{"body": self.FINDINGS, "user": {"login": author}}]
        with mock.patch.object(bl, "rest_list", lambda path: comments):
            return bl.research_done_reason(row, trusted=TRUSTED)

    def test_stranger_findings_comment_does_not_mark_research_done(self):
        self.assertIsNone(self.done_reason("some-stranger"))

    def test_owner_findings_comment_marks_research_done(self):
        self.assertEqual(self.done_reason("deanjstone"), "a findings comment is on the issue")

    def test_trusted_comments_keeps_only_trusted_authors(self):
        comments = [{"body": "a", "user": {"login": "deanjstone"}},
                    {"body": "b", "user": {"login": "some-stranger"}},
                    {"body": "c", "user": None}]
        kept = bl.trusted_comments(comments, TRUSTED)
        self.assertEqual([comment["body"] for comment in kept], ["a"])


if __name__ == "__main__":
    unittest.main()
