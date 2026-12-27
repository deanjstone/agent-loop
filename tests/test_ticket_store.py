#!/usr/bin/env python3
"""Unit tests for hooks/ticket_store.py (config#2439).

Run: `python3 tests/test_ticket_store.py` (CI runs it through tests/ticket_store.bats).
"""

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def load_ticket_store():
    spec = importlib.util.spec_from_file_location("ticket_store", REPO_ROOT / "hooks" / "ticket_store.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SAMPLE_STORE_ONLY = """---
id: fix-login-redirect-0c8e55
title: "Fix the login redirect loop"
repo: "acme-org/config"
type: bug
state: open
created: "2026-12-10"
pinned: true
held: false
unblocks: []
blocked_by: []
custom_note: "keep me verbatim"
---

Signing in from a deep link sends the user back to the login page.
"""

SAMPLE_FILED = """---
id: private-58-flip-repo
title: "flip-repo: ticket-store import"
repo: "acme-org/tracker"
type: feat
state: open
created: "2026-12-15"
pinned: false
held: false
unblocks: []
blocked_by: []
issue: "https://github.com/acme-org/tracker/issues/58"
labels: ["type:feat", "wave:w1", "mode:afk", "needs:owner"]
---

Body of filed ticket.
"""

SAMPLE_NEEDS_OWNER = """---
id: ask-owner-choice-1a2b3c
title: "Confirm deployment target"
repo: "acme-org/argus"
type: feat
state: open
created: "2026-12-14"
pinned: false
held: false
unblocks: []
blocked_by: []
needs_owner: true
---

Need owner choice between option A and option B.
"""


class TicketStoreTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ts = load_ticket_store()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.ticket_dir = Path(self.tmp.name) / "tickets"
        self.ticket_dir.mkdir()
        (self.ticket_dir / "fix-login-redirect-0c8e55.md").write_text(SAMPLE_STORE_ONLY, encoding="utf-8")
        (self.ticket_dir / "private-58-flip-repo.md").write_text(SAMPLE_FILED, encoding="utf-8")
        (self.ticket_dir / "ask-owner-choice-1a2b3c.md").write_text(SAMPLE_NEEDS_OWNER, encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def test_ref_and_url_helpers(self):
        self.assertTrue(self.ts.is_ticket_ref("ticket:fix-login-redirect-0c8e55"))
        self.assertFalse(self.ts.is_ticket_ref("acme-org/config#2439"))
        self.assertFalse(self.ts.is_ticket_ref("ticket:"))
        self.assertFalse(self.ts.is_ticket_ref("ticket:Bad-Case"))
        self.assertFalse(self.ts.is_ticket_ref("ticket:a/b"))
        self.assertEqual(self.ts.ticket_id_from_ref("ticket:fix-login-redirect-0c8e55"), "fix-login-redirect-0c8e55")
        self.assertIsNone(self.ts.ticket_id_from_ref("acme-org/config#2439"))
        self.assertEqual(
            self.ts.issue_ref_from_url("https://github.com/acme-org/tracker/issues/58"),
            "acme-org/tracker#58",
        )
        self.assertEqual(
            self.ts.repo_from_pr_url("https://github.com/acme-org/config/pull/2440"),
            "acme-org/config",
        )

    def test_parse_and_read_ticket(self):
        t = self.ts.read_ticket("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertEqual(t["id"], "fix-login-redirect-0c8e55")
        self.assertEqual(t["slot_key"], "ticket:fix-login-redirect-0c8e55")
        self.assertEqual(t["repo"], "acme-org/config")
        self.assertEqual(t["type"], "bug")
        self.assertEqual(t["state"], "open")
        self.assertTrue(t["pinned"])
        self.assertFalse(t["held"])
        self.assertTrue(t["is_store_only"])
        self.assertFalse(t["needs_owner"])
        self.assertEqual(t["mode"], "AFK")

        filed = self.ts.read_ticket("private-58-flip-repo", self.ticket_dir)
        self.assertFalse(filed["is_store_only"])
        self.assertEqual(filed["slot_key"], "acme-org/tracker#58")
        self.assertEqual(filed["issue_ref"], "acme-org/tracker#58")
        self.assertIn("needs:owner", filed["labels"])

    def test_list_needs_owner_returns_store_only_open_tickets_only(self):
        items = self.ts.list_needs_owner(self.ticket_dir)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["slot_key"], "ticket:ask-owner-choice-1a2b3c")
        self.assertEqual(items[0]["repository"]["nameWithOwner"], "acme-org/argus")
        self.assertIsNone(items[0]["number"])
        self.assertEqual(items[0]["source"], "store")

    def test_set_and_clear_needs_owner_preserves_unknown_front_matter(self):
        self.ts.set_needs_owner(
            "ticket:fix-login-redirect-0c8e55",
            True,
            comment_text="Need owner decision: option A or B?",
            ticket_dir=self.ticket_dir,
            commit=False,
        )
        t = self.ts.read_ticket("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertTrue(t["needs_owner"])
        self.assertIn("Need owner decision: option A or B?", t["body"])
        raw = Path(t["file"]).read_text(encoding="utf-8")
        self.assertIn('custom_note: "keep me verbatim"', raw)
        self.assertEqual(len(self.ts.list_needs_owner(self.ticket_dir)), 2)

        self.ts.set_needs_owner(
            "ticket:fix-login-redirect-0c8e55",
            False,
            comment_text='owner answered: "Example option"',
            ticket_dir=self.ticket_dir,
            commit=False,
        )
        t2 = self.ts.read_ticket("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertFalse(t2["needs_owner"])
        self.assertIn('owner answered: "Example option"', t2["body"])
        raw2 = Path(t2["file"]).read_text(encoding="utf-8")
        self.assertIn('custom_note: "keep me verbatim"', raw2)
        self.assertEqual(len(self.ts.list_needs_owner(self.ticket_dir)), 1)

    def test_resolution_and_close_lifecycle(self):
        ok, msg = self.ts.verify_resolution("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertFalse(ok)
        self.assertIn("no Resolution", msg)

        resolution_body = (
            "Nothing for you to do.\n\n"
            "## What now works\n\nRedirect loop is fixed.\n\n"
            "## Resolution evidence\n\n- PR merged.\n\n"
            "<!-- t3-worker-receipt: resolution.sh -->\n"
        )
        self.ts.append_comment("ticket:fix-login-redirect-0c8e55", resolution_body, ticket_dir=self.ticket_dir, commit=False)

        ok, msg = self.ts.verify_resolution("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertTrue(ok, msg)
        self.assertTrue(self.ts.has_resolution_receipt("ticket:fix-login-redirect-0c8e55", self.ticket_dir))

        ok_closed, _ = self.ts.verify_closed("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertFalse(ok_closed)

        self.ts.close_ticket(
            "ticket:fix-login-redirect-0c8e55",
            comment_text="Verified: `ticket:fix-login-redirect-0c8e55`; PR merged",
            ticket_dir=self.ticket_dir,
            commit=False,
        )
        ok_res_after, msg_after = self.ts.verify_resolution("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertFalse(ok_res_after)
        self.assertIn("closed", msg_after)

        ok_closed_after, msg_closed = self.ts.verify_closed("ticket:fix-login-redirect-0c8e55", self.ticket_dir)
        self.assertTrue(ok_closed_after, msg_closed)
        raw = (self.ticket_dir / "fix-login-redirect-0c8e55.md").read_text(encoding="utf-8")
        self.assertIn('custom_note: "keep me verbatim"', raw)
        self.assertIn("state: closed", raw)

    def test_refresh_and_rank_invoke_cli(self):
        stub = Path(self.tmp.name) / "fake-ticket-cli.sh"
        log_file = Path(self.tmp.name) / "cli.log"
        stub.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "%s\\n" "$*" >> "{log_file}"\n'
            'if [ "$1" = "refresh" ]; then\n'
            '  echo \'{"checked":1,"skipped":2,"updated":[{"id":"private-58-flip-repo","issue":"https://github.com/acme-org/tracker/issues/58","from":"closed","to":"open"}],"errors":[]}\'\n'
            '  exit 0\n'
            'fi\n'
            'if [ "$1" = "rank" ]; then\n'
            '  echo \'[{"position":1,"id":"fix-login-redirect-0c8e55","slot_key":"ticket:fix-login-redirect-0c8e55","title":"Fix the login redirect loop","repo":"acme-org/config","type":"bug","state":"open","created":"2026-12-10","pinned":true,"score":20,"breakdown":[],"issue":null,"issue_ref":null,"file":"'
            + str(self.ticket_dir / "fix-login-redirect-0c8e55.md")
            + '","body":"Signing in.","parent":null,"blocked_by":[],"unblocks":[],"portfolio":false,"part_of_started_map":false,"budget_exempt":null,"saves":null,"extra":{}}]\'\n'
            '  exit 0\n'
            'fi\n'
            'exit 2\n',
            encoding="utf-8",
        )
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)

        old = os.environ.get("TICKET_STORE_CMD")
        os.environ["TICKET_STORE_CMD"] = str(stub)
        try:
            res = self.ts.refresh_tickets(self.ticket_dir)
            self.assertEqual(res["checked"], 1)
            self.assertEqual(len(res["updated"]), 1)

            ranked = self.ts.rank_tickets(self.ticket_dir, running_bugs=1, running_repos=["acme-org/argus"])
            self.assertEqual(len(ranked), 1)
            self.assertEqual(ranked[0]["slot_key"], "ticket:fix-login-redirect-0c8e55")
        finally:
            if old is None:
                os.environ.pop("TICKET_STORE_CMD", None)
            else:
                os.environ["TICKET_STORE_CMD"] = old

        calls = log_file.read_text(encoding="utf-8").splitlines()
        self.assertTrue(any(c.startswith("refresh ") and "--json" in c for c in calls))
        self.assertTrue(any(c.startswith("rank ") and "--running-bugs 1" in c and "--running-repo acme-org/argus" in c for c in calls))

    def test_refresh_partial_errors_still_returns_json(self):
        stub = Path(self.tmp.name) / "partial-refresh.sh"
        stub.write_text(
            "#!/usr/bin/env bash\n"
            'echo \'{"checked":0,"skipped":1,"updated":[],"errors":[{"id":"bad","issue":"https://github.com/a/b/issues/1","error":"not found"}]}\'\n'
            "exit 1\n",
            encoding="utf-8",
        )
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        old = os.environ.get("TICKET_STORE_CMD")
        os.environ["TICKET_STORE_CMD"] = str(stub)
        try:
            res = self.ts.refresh_tickets(self.ticket_dir)
            self.assertEqual(len(res["errors"]), 1)
            self.assertEqual(res["errors"][0]["id"], "bad")
        finally:
            if old is None:
                os.environ.pop("TICKET_STORE_CMD", None)
            else:
                os.environ["TICKET_STORE_CMD"] = old

    def test_resolve_ticket_dir_empty_env_disables(self):
        old = os.environ.get("TICKET_DIR")
        os.environ["TICKET_DIR"] = ""
        try:
            self.assertIsNone(self.ts.resolve_ticket_dir())
        finally:
            if old is None:
                os.environ.pop("TICKET_DIR", None)
            else:
                os.environ["TICKET_DIR"] = old


REOPEN_TICKET = """---
id: private-10-reopen
title: "Reopened ticket"
repo: "acme-org/tracker"
type: dev
state: closed
created: "2026-12-10"
pinned: false
held: false
unblocks: []
blocked_by: []
issue: "https://github.com/acme-org/tracker/issues/10"
---

Body of a ticket whose issue was reopened on GitHub.
"""

REFRESH_STUB = """#!/bin/sh
dir=""
dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) dir="$2"; shift ;;
    --dry-run) dry=1 ;;
  esac
  shift
done
file="$dir/private-10-reopen.md"
if grep -q '^state: closed' "$file"; then
  if [ "$dry" = 0 ]; then
    sed -i -e 's/^state: closed/state: open/' -e 's/^created: "\\(.*\\)"/created: \\1/' "$file"
  fi
  printf '%s\\n' '{"checked":1,"skipped":0,"updated":[{"id":"private-10-reopen","issue":"https://github.com/acme-org/tracker/issues/10","from":"closed","to":"open"}],"errors":[]}'
else
  printf '%s\\n' '{"checked":1,"skipped":0,"updated":[],"errors":[]}'
fi
"""


class TicketStoreCheckoutTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ts = load_ticket_store()

    def git(self, *args, cwd):
        return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.bare = root / "origin.git"
        self.store = root / "private"
        self.tickets = self.store / "tickets"
        self.git("init", "-q", "--bare", "-b", "main", str(self.bare), cwd=root)
        self.store.mkdir()
        self.git("init", "-q", "-b", "main", cwd=self.store)
        self.git("config", "user.name", "test", cwd=self.store)
        self.git("config", "user.email", "test@example.invalid", cwd=self.store)
        self.tickets.mkdir()
        (self.tickets / "private-10-reopen.md").write_text(REOPEN_TICKET, encoding="utf-8")
        self.git("add", "-A", cwd=self.store)
        self.git("commit", "-q", "-m", "chore(tickets): seed", cwd=self.store)
        self.git("remote", "add", "origin", "https://github.com/acme-org/tracker.git", cwd=self.store)
        self.git("config", "url.{}.insteadOf".format(self.bare), "https://github.com/acme-org/tracker.git", cwd=self.store)
        self.git("push", "-q", "origin", "main", cwd=self.store)
        stub = root / "refresh-stub.sh"
        stub.write_text(REFRESH_STUB, encoding="utf-8")
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        self.env_old = {key: os.environ.get(key) for key in ("TICKET_DIR", "TICKET_STORE_CMD", "TICKET_STORE_NO_GIT")}
        os.environ["TICKET_DIR"] = str(self.tickets)
        os.environ["TICKET_STORE_CMD"] = str(stub)
        os.environ.pop("TICKET_STORE_NO_GIT", None)

    def tearDown(self):
        for key, value in self.env_old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def origin_ticket(self):
        return self.git("show", "main:tickets/private-10-reopen.md", cwd=self.bare)

    def test_verify_states_reports_stale_origin_then_passes_after_refresh(self):
        ok, lines = self.ts.verify_states(self.tickets)
        self.assertFalse(ok)
        self.assertIn("origin/main says closed, GitHub says open", lines[0])
        self.assertEqual(self.origin_ticket(), REOPEN_TICKET)

        self.ts.refresh_tickets(self.tickets)
        ok, lines = self.ts.verify_states(self.tickets)
        self.assertTrue(ok)
        self.assertIn("states match their issues", lines[0])

    def test_refresh_pushes_one_line_state_change_and_leaves_checkout_clean(self):
        result = self.ts.refresh_tickets(self.tickets)
        self.assertEqual([c["to"] for c in result["updated"]], ["open"])
        self.assertEqual(self.git("status", "--porcelain", cwd=self.store), "")
        self.assertEqual(self.origin_ticket(), REOPEN_TICKET.replace("state: closed", "state: open"))
        self.assertEqual(self.git("rev-list", "--count", "main", cwd=self.bare).strip(), "2")

    def test_refresh_read_path_twice_leaves_status_clean_and_no_second_commit(self):
        self.ts.refresh_tickets(self.tickets)
        second = self.ts.refresh_tickets(self.tickets)
        self.assertEqual(second["updated"], [])
        self.assertEqual(self.git("status", "--porcelain", cwd=self.store), "")
        self.assertEqual(self.git("rev-list", "--count", "main", cwd=self.bare).strip(), "2")


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()


class TicketCommitFromWorkerCheckoutTest(unittest.TestCase):
    """A ticket commit from a detached worker worktree reaches the store's main (config#2453)."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.home = self.tmp / "home"
        self.bare = self.tmp / "remote.git"
        self.store = self.home / "repos" / "private"
        self.worktree = self.tmp / "worker"
        self.old_home = os.environ.get("HOME")
        self.old_env = {key: os.environ.get(key) for key in ("TICKET_STORE_NO_GIT", "TICKET_STORE_NO_PUSH")}
        os.environ["HOME"] = str(self.home)
        os.environ.pop("TICKET_STORE_NO_GIT", None)
        os.environ.pop("TICKET_STORE_NO_PUSH", None)
        os.environ.update({"GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "t@example.com",
                           "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "t@example.com"})
        git("init", "-q", "--bare", "-b", "main", str(self.bare))
        self.store.mkdir(parents=True)
        git("init", "-q", "-b", "main", cwd=self.store)
        (self.store / "tickets").mkdir()
        (self.store / "tickets" / "48-ticket.md").write_text("ticket 48\n", encoding="utf-8")
        git("add", "tickets", cwd=self.store)
        git("-c", "core.hooksPath=/dev/null", "commit", "-q", "-m", "chore: seed tickets", cwd=self.store)
        git("remote", "add", "origin", "https://github.com/acme-org/tracker.git", cwd=self.store)
        git("config", f"url.{self.bare}.insteadOf", "https://github.com/acme-org/tracker.git", cwd=self.store)
        git("push", "-q", "origin", "main", cwd=self.store)
        git("worktree", "add", "-q", "--detach", str(self.worktree), "origin/main", cwd=self.store)

    def tearDown(self):
        if self.old_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self.old_home
        for key, value in self.old_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def test_detached_worktree_commit_is_pushed_to_store_main(self):
        ticket_store = load_ticket_store()
        ticket_path = self.worktree / "tickets" / "48-ticket.md"
        ticket_path.write_text("ticket 48, commented\n", encoding="utf-8")
        ticket_store._maybe_git_commit(ticket_path, "chore(tickets): comment on ticket 48")
        self.assertEqual(git("--git-dir", str(self.bare), "log", "-1", "--format=%s", "main"),
                         "chore(tickets): comment on ticket 48")
        self.assertEqual(git("--git-dir", str(self.bare), "show", "main:tickets/48-ticket.md"),
                         "ticket 48, commented")

    def test_feature_branch_checkout_still_commits_nothing(self):
        ticket_store = load_ticket_store()
        git("switch", "-q", "-c", "feat/x", cwd=self.worktree)
        ticket_path = self.worktree / "tickets" / "48-ticket.md"
        ticket_path.write_text("ticket 48, on a branch\n", encoding="utf-8")
        ticket_store._maybe_git_commit(ticket_path, "chore(tickets): comment on ticket 48")
        self.assertEqual(git("--git-dir", str(self.bare), "log", "-1", "--format=%s", "main"), "chore: seed tickets")


if __name__ == "__main__":
    unittest.main()
