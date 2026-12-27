"""Queue research skip (config#2120): a Resolution or Findings heading anywhere marks the issue answered.

A comment whose first line is `Nothing for you to do.` and that carries `## Resolution evidence`
further down was not skipped, so the research lane started a second child on an answered question.

Runs under `python3 -m unittest tests.test_research_done_heading_anywhere`.
"""
import importlib.util
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "hooks" / "backlog-labels.py"
spec = importlib.util.spec_from_file_location("backlog_labels", SCRIPT)
bl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bl)

TRUSTED = {"deanjstone"}
ROW = {"repo": "acme-org/config", "number": 2120}
OWNER = {"login": "deanjstone"}


class ResolutionOrFindingsHeadingAnywhere(unittest.TestCase):
    def done_reason(self, body):
        comments = [{"body": body, "user": OWNER}]
        with mock.patch.object(bl, "rest_list", lambda path: comments):
            return bl.research_done_reason(ROW, trusted=TRUSTED)

    def test_resolution_evidence_heading_below_a_first_line_marks_answered(self):
        body = (
            "Nothing for you to do.\n\n"
            "The verdict did not change.\n\n"
            "## Owner steps\n\nNone.\n\n"
            "## What now works\n\nThe queue skips the row.\n\n"
            "## Resolution evidence\n\nPR linked, CI green.\n"
        )
        self.assertEqual(self.done_reason(body), "a Resolution comment is on the issue")

    def test_findings_heading_below_a_first_line_marks_answered(self):
        body = "Pass complete.\n\n## Findings\n\nThe answer is yes.\n"
        self.assertEqual(self.done_reason(body), "a findings comment is on the issue")

    def test_heading_level_is_any_of_one_to_six(self):
        body = "Nothing for you to do.\n\n### Resolution\n\nDone.\n"
        self.assertEqual(self.done_reason(body), "a Resolution comment is on the issue")

    def test_resolution_word_in_prose_does_not_mark_answered(self):
        body = "Nothing for you to do.\n\nThe Resolution is still open to the owner.\n"
        self.assertIsNone(self.done_reason(body))

    def test_comment_with_no_such_heading_keeps_the_row(self):
        body = "Nothing for you to do.\n\n## Owner steps\n\nRun the check.\n"
        self.assertIsNone(self.done_reason(body))


if __name__ == "__main__":
    unittest.main()
