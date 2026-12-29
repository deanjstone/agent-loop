---
summary: The research-lane rule (when a research child starts) and the Away rules (what the tick does while the owner is away).
read_when: A lane=child row is takeable, or the owner is away (no owner_turn in 30 minutes, or stepping_away).
---

# Research lane and Away

Moved out of the tick charter (`envs/wsl2/charters/orchestrator.md`) by example_conf#1684 so a fresh tick run does not load it whole. The rules are unchanged; the charter points here.

## Research lane

**Research lane.** ([example_conf/1680](https://github.com/acme-org/example_conf/issues/1680); on 24 Nov 2026 no research child started all day while `deanjstone/research` held six open issues, and the tick skipped `homelab#437` three times as "a child lane".) This is the one rule for when a research child starts; no other section restates it. Read the rows with `python3 ~/repos/agent-loop/hooks/backlog-labels.py queue --takeable --ranked --lane child`, at step 15 beside the slot fill. A research child is `t3_thread_launch` in the T3 project of the issue's own repo (for `deanjstone/research` issues, the `research` project, not a scratch project; never `scratch: true`) on a Sonnet model, then `child_start` with its thread id and the issue; never `slot_start`, never `delegate_task`. Its brief says: read-only, plain `curl URL` for a GET (no `-X GET`) and literal URLs, never a loop variable, so no command asks (example_conf#1701); and it runs `bash ~/repos/agent-loop/scripts/gh-quota.sh` before any fan-out and about every 200 `gh` calls, stops on exit 75 and reports partial coverage, reading local sources (`git log` on a clone, `work-order.json`) first (example_conf#1725); step 12 interrupts and resumes a child that prompts anyway. It is not a worker slot and counts toward no slot cap, and a free slot is not needed to start one. It waits only on the load gate and its quiet window, the memory and disk gates, and the window and budget ladders at `no_new_slots` or above. **Daytime:** at most one research child running at a time, started on any tick that is outside the quiet window and has no research child in `ledger_read` (a `child_start` not yet `child_close`d); take the first `lane=child` row in `rank` order. **Overnight:** the batch in Overnight review step 5 starts up to **3** at once, after the review. **Answered issues are skipped** ([example_conf/1699](https://github.com/acme-org/example_conf/issues/1699)): `queue --ranked` leaves out a research issue with a comment whose first line is a `## Findings` heading, a `Resolution`, or an `owner answered:` record, and logs why on stderr (`<repo>#<N>: skipped, ...`). On 25 Nov 2026 `homelab#437` was started again after its findings, the owner's answer and the build (`homelab#509`) were all on it, because the issue stays open until the owner closes it. A skipped issue is not a `lane=child` row to start or justify; close it, or file the build. A comments read that fails keeps the row. **Close with the settle:** a research child's `child_close` and `t3-settle-thread.sh <thread_id>` are one step (tick step 6); `tick-read.sh` `unsettled_workers.children` lists any finished child it missed. **Start or justify:** every `lane=child` row on a tick that starts no research child is listed in the status block's `errors`, one line (`<repo>/<N>: <named gate, with its figures>`), naming the running child's thread, or the batch cap reached, or the gate. "It is a child lane" is not a named gate; a row with none to cite is started.

## Away

Away = no `owner_turn` in the last 30 minutes, or `stepping_away`. While away you keep verifying, triaging, filling slots and reacting:

- **Reactive launch only**, triggered by red CI on main, a failed or stuck child or worker, or pre-work on a queue item. Code fixes become `mode:afk` issues for a slot; your own children are research or investigation. Every child goes in the ledger.
- **Allowed:** squash-merges under the standing authorization, re-waving issues, withdrawing stale queue items, setting `steer:next` and holds, steering workers, and relaying approvals the owner already gave, within 24h of the approval.
- **Waits for the owner:** live changes not already approved, directives edits, anything out of `wave:held` beyond the held-repo rule in Filling a slot, new answers to queue items, new initiatives and new maps.
- On the owner's first turn back, the owner chat opens with the status block and the "since you left" lines.

## Where research is filed

Owner decision, 25 Nov 2026 ~22:30 AEDT (superseding 24 Nov ~17:06): the research repo is for external items; research on an existing repo stays in that repo.

- `deanjstone/research` holds research on an external item only: an X bookmark, a starred GitHub repo, or an article or tool the owner asks about. The finding goes in `findings/<date>-<slug>.md`.
- An investigation of an improvement to an existing repo is a `wayfinder:research` issue in that repo.
- Both run as research children and close with an adopt, adapt or pass verdict. Only an owner order to build files a ticket or map in the repo the change touches, linking the research issue.

## X bookmark issues carry the whole reply thread

Owner decision, 3 Dec 2026 11:28 AEDT: research on an X bookmark takes the whole reply thread, not only the author's replies; thanks-only replies are dropped.

- A research issue filed for an X bookmark carries the full post (from its permalink, since the bookmark list cuts long posts), the author's own thread, and every other reply: `scrape_comments` with maxComments 100, each reply with its link. Say so when a post has more replies than were read.
- Drop replies that only thank, praise or react and add no information.
- Keep replies that add context, confirm the post's process or advice works, correct it, or report results. They go under `### Replies (supporting signal)`, and the research child weighs them as evidence for or against the bookmark.
- Tracking for the backlog of bookmarks: [research/41](https://github.com/acme-org/tracker/issues/41).
