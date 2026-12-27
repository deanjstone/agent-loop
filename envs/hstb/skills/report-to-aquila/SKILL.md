---
name: report-to-aquila
description: Close out a thread that reports to the orchestrator (a slot worker, approval thread or research child). Verifies its claims, posts the Resolution, reports, and stops on a Ready to settle line. Run it last.
---

# /report-to-aquila

Run this as the last act of a thread that reports to the orchestrator (Aquila). It leaves the orchestrator one thing to do on its next tick: verify and settle. Read the thread's own claims as unproven until step 1 passes.

Work through the steps in order. Show every time in AEDT.

## 1. Verify

Check your own claims before you make them.

- Run `bash ~/.claude/hooks/verify-claim.sh <kind> <target>` for each claim you will make: `merged` (`<url|owner/repo#N>`), `resolution` (`<owner/repo>#N`: a Resolution comment exists and the issue is still open), `pushed` (`<owner/repo>@<sha>`: the merge SHA is on `main` and every push-triggered run for it succeeded) and `tests` (`<local-repo-path> <sha>`). Never run `closed` on your own issue: you leave the issue open, and only the orchestrator closes it after verifying. A non-zero exit fails the claim. Prefer `pushed` or the PR's green CI to `tests`: they read CI and re-run nothing. `tests` is for a branch with no CI on the SHA; it waits for free memory (2000 MB available, `some avg60` under 10) and refuses to start if none comes, runs single-worker with a 1536 MB heap cap, and is killed after 60 minutes (example_conf#1271). Run nothing else heavy beside it. `tests` runs the first gate the commit has: `scripts/check.sh`, a package.json `test` script, `tests/*.bats`, then Python tests (`pytest`, else `python3 -m unittest discover tests`).
- `tests` exits 1 with `no test runner detected` when the commit has none of those. That is not a failed test: do not report `failed` for it. Say "no test runner detected" in the Resolution and rest the claim on CI evidence: the PR's green checks (`verify-claim.sh pr`) and `pushed` on the merge SHA. Only a runner that ran and exited non-zero, or timed out, fails the claim.
- Check main CI on the merge SHA is done and green (`gh run list --branch main --commit <sha>`). Where main skips the merge push by design, check the merge tree equals the PR-tested head tree instead. A red main on your merge SHA is fixed first: revert the merged PR, then redo it in a new PR; never fix forward, and do not report `complete` over it.
- Any check fails → the outcome is `failed`, not `complete`. Say which check and quote its output. A question for the owner → `needs_owner`.

## 1a. Hand-over at PR ready (config#2237)

A slot worker that hands over with `slot_await_ci` `merge_on_green: true` has not merged. Its claims are `PR ready` and `green-pending` on the PR's head SHA (`verify-claim.sh pr <owner/repo>#<N>` reports the checks). Do not claim `merged` or `pushed` before the merge, and do not run `gh pr merge` yourself: the merge-on-green watch merges it once every check is green, and the orchestrator moves the slot on. A PR that is already merged is verified with `merged` and `pushed` as step 1 says.

## 2. Brief

Write the `session-brief` recap (see that skill for the format): project and branch, what changed, commits and PRs (markdown links), deploys, open items. 20 lines or fewer; skip an empty section.

## 3. Record

Post the recap on the issue as the Resolution (`gh issue comment --body-file`, written from a quoted heredoc and read back), then leave the issue open: run no `gh issue close`, and use `Refs #N` rather than a closing keyword in every commit, PR title and PR body (the `issue-close-guard` hook blocks both). Aquila verifies and closes. A brief that says otherwise loses to this rule; leave the issue open anyway.

- Write it in the owner-first shape (example_conf#1491), in this order:
  1. First line: the owner's next action, or `Nothing for you to do.`
  2. `## Owner steps`, numbered, one command each, with its effect and a time estimate. Write literal commands, never a description. Leave the heading out when there are none.
  3. `## What now works`: one line in plain terms the owner can try.
  4. `## Resolution evidence`, last: SHAs, CI runs, test output and the `Verified: <verify-claim results, CI run or tree check, PR state>` line. Nothing is dropped; it moves down. The heading keeps the word Resolution, which `verify-claim.sh resolution` looks for.
- Write every GitHub link as a markdown link, never bare: issue `[argus/1073](https://github.com/deanjstone/argus/issues/1073)`, PR `[argus#1060](https://github.com/deanjstone/argus/pull/1060)`, run `[CI run](url)`. Tool arguments keep their own formats. Show every time in AEDT.

A thread with no issue records the same brief in its final message and says so.

## 4. Hygiene

Confirm each, and fix or list anything that fails:

- `pendingRequestCount` is 0 (`t3_thread_read` on this thread, `limit: 1, runLimit: 1, maxCharsPerItem: 1`). A pending prompt means you are blocked, not done.
- No background job or Monitor is running: `TaskStop` every one still listed in `pendingBackgroundTasks`, including stacked duplicates on one command (example_conf#1434).
- No live PR watch: `unwatch_pull_request` for each PR you watched. Leave the PR linked to the thread (owner decision, 27 Nov 2026 06:43 AEDT); never `unlink_pull_request` it.
- No dev server or browser page left running: kill each dev server, browser and watcher you started, by the PID you started, never another session's, and delete your own scratch build output (`dist/`, `.next/`, `node_modules/.cache`, temp files you made). Leave the worktree itself and anything you did not create.
- Record `df -h /` and `free -m` (run last, after the cleanup) as two lines under Resolution evidence in step 3, so a leftover load shows in the record.
- List any worktree this thread created, with its path, for cleanup. Never remove your own.

## 5. Report

- **A slot worker:** call `slot_report` (`complete`, `needs_owner` or `failed`, with a one-line note and the PR URL). After it returns, check the `slot_report` result before anything else, then wake the orchestrator once. Run `bash ~/.claude/hooks/tick-webhook-post.sh <issue> <outcome>` (a webhook POST of `{issue, outcome}`; exit 0 means it posted, or merged into a tick already queued or running, so send no thread message either way). On any non-zero exit (exit 3: no `~/.argus/loop-wake/tick-webhook.url` on this host; exit 4: the POST failed), the helper prints `send mode: steer` or `send mode: queue` from the tick thread's run state: send exactly one `t3_thread_send` to the orchestrator thread with message `[afk-nudge] <issue> <outcome>`, in that mode (`steer` when the tick thread has an active run, `queue` when idle or its state cannot be read, never dropping the nudge), and a `clientRequestId`.
  - **The webhook URL is a secret** (example_conf#1536). The helper reads it from the file inside its own call and hands it to `curl` on stdin. Never `cat`, echo or quote the file, never put the URL on a command line, and never paste it into the Resolution or a doc. Run no `curl` of your own. The tick schedule's `dedupe.coalesceKey` merges reports that arrive close together into one run, so several workers reporting at once wake one tick.
  - **Recorded** means the call returned a slot whose `report` is non-null with your outcome. Anything else is not a report (example_conf#1392): a refusal such as `cannot report on <issue>: it is ready, not running`, an error, a missing tool, or `report: null`.
  - **Not recorded:** send no `[afk-nudge]`, because it would tell the orchestrator you reported when loop-state holds no report. Add one line to the Resolution: `slot_report refused: <the error, quoted>`. Retry nothing and never call `slot_start`: only the orchestrator starts a slot. When the slot is `ready` or `awaiting_ci` ("not running"), you woke outside the ledger: the orchestrator starts the slot and wakes you in this thread with the CI result, and you report then. For any other refusal (held by another thread, parked, tool missing) the owner sees the `Not reported:` line in step 6.
- **Any other thread** (approval thread, research child): wake the orchestrator the same way, with your thread id in place of the issue: `bash ~/.claude/hooks/tick-webhook-post.sh <threadId> <complete|needs_owner|failed>` (example_conf#1682: a webhook run is a fresh tick session, where a thread send resumes the orchestrator's one long-lived session, up to 960k tokens of context). Exit 0 means it posted, or merged into a tick already queued or running, so send no thread message. On any non-zero exit, the helper prints the send mode (`steer` when the tick thread has an active run, `queue` when idle or its state cannot be read): send exactly one `t3_thread_send` to the orchestrator thread with message `[aquila-nudge] <threadId> <complete|needs_owner|failed>`, in that mode, and a `clientRequestId`. The issue is the record.

The orchestrator thread id is in your launch prompt. Without one, report in the final message and send no nudge.

## 6. Stop

End the turn with exactly one last line:

`Ready to settle: <issue> <outcome>`

When `slot_report` was not recorded (step 5), end on this line instead, and never on `Ready to settle:`:

`Not reported: <issue> <outcome>: slot_report refused: <error>`

Never settle itself: no `t3_thread_organize`, no `child_close`, no `slot_close`. The orchestrator verifies the close and settles the thread.
