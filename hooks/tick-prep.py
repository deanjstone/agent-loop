#!/usr/bin/env python3
"""Script-first tick: run the routine tick steps without a model and write a work order.

example_conf#1263 (review #1258 R2, map #1260). `loop-wake.sh` runs this before it decides to
wake the orchestrator; the woken tick reads the work order in place of repeating the steps.

  tick-prep.py [--state-dir DIR] [--now ISO] [--out FILE] [--directives FILE] [--host wsl2|homelab] [--no-state]

Steps (each independent: one that fails reports its own error and the others still run):

  wave_check   open issues filed since DIR/wave-check.since (24 h ago when missing), skipping
               wave:held: the issues the tick judges against the current waves. At most 10 per
               pass; `truncated` counts the rest, left for the next pass. With `w1_cap` in the directives
               (--directives) it adds `cap` ({limit, actionable, overflow, free}), `over_cap` on each issue
               (a new W1 filing when W1 already holds `limit` actionable issues; a bug, a steer:next issue
               and an incident stay) and `topup`, up to 5 of the oldest actionable W2 issues to promote
               into the free places, each proposed once (<state>/wave-topup.seen, 7 days; example_conf#1398).
  map_close    open `wayfinder:map` issues whose sub-issues are all closed (at least one): the
               closes the tick verifies. At most 5 per pass. A map whose body names an open issue
               (`owner/repo#N`, an issues URL or a bare `#N`) that is not among its sub-issues is left
               out and listed in `held` with those issues (example_conf#1460: a transfer left maps
               with open work off their native children). A reference gh cannot read holds the map too
               and goes to `errors`; a 404 reference or a pull request is skipped.
  trunk_health `scripts/trunk-health.sh <repo> <since>` for every active repo (the work order keeps the
               key's name; it is the health of `main` after merges). Every repo is branch + PR
               (example_conf#1763, which retires example_conf#1185), so the set is the owner's
               non-archived, non-fork repos pushed within the last 14 days (one `gh repo list` for the
               owner and for each org in TICK_PREP_ORGS), at most 4 checked at once (example_conf#1275),
               and `since` is 14 days ago. The directives record's `trunk_repos` and `pr_flow_repos` are
               not read (example_conf#1423, example_conf#1778). Without --directives the step does not
               run and the entry is absent.
               Each entry is {repo, verdict ok|soft|fail|none, since, line}:
               `soft` (exit 3, `HEALTH: soft <criterion>`: 3 reds in one Sydney day, the soft pause of
               example_conf#1456) carries `criterion`, `report` and `new` like a fail and wakes the model
               once, but files no `needs:owner` issue and has no `pause_issue`; the 4th red is a `fail`.
               `fail` adds `criterion`, `report` (the script's output, its last 2000 characters, for the first fails up to 6000 in all) and
               `new` (false when DIR/trunk-health.seen already holds that same line for the repo, or
               when an open `needs:owner` issue of PAUSE_ISSUE_REPO already carries this pause), and
               `pause_issue` {number, url} when such an issue exists (example_conf#1722): it names the
               repo and criterion in a `trunk-health-pause: <repo> <criterion>` line, or says
               trunk-health with the repo and the criterion. The tick comments there, on either host,
               and files a new issue only when `pause_issue` is absent. One `gh issue list` a poll,
               only while a repo fails; a lookup that fails is one `errors` line and leaves `new` as it was;
               `none` (exit 2, a missing HEALTH line) puts its reason in `errors`.

  flags        the promotion flag watch (charter step 16a, example_conf#1276). Reads the open flags from
               the notice board (GET /promotion-flags with the device token: NOTICE_BOARD_TOKEN, else
               ~/.argus/sample_board/token), compares them with DIR/flags.last, and for each flag that
               is gone asks gh whether the repo's `deploy` has reached it (`compare` is identical or
               ahead: promoted, recorded at the SHA `deploy` is at, so a flag replaced and approved
               between two polls names the approved SHA, example_conf#1441; behind or diverged:
               withdrawn, dropped). The same check runs on every flag the board still lists
               (example_conf#1713): "Approve flagged" promotes every card in one tap and the board can lag
               a poll, so an open flag `deploy` already holds is dropped from `open` and recorded as
               promoted, never named as queued. `deploy` is read once per repo per pass; a flag whose
               read fails stays open with `unverified: true` and an `errors` line. For each open flag the
               hub's `queue` field (example_hub#87, config#1518) says where the owner's approval stands:
               a flag queued (`state: queued` for its SHA) is listed in `flags.queued` with `repo`,
               `short_sha`, `approved_at`, `behind` and `waiting_since` (when the approval started
               waiting, the hub's `approvedAt`), never as unapproved. A queued flag waiting over 30
               minutes carries `key` `<repo> <sha>` and `new` (false once DIR/wake.seen `promotion_queued`
               holds it) and sets needs_model once, reason `promotion_queued`. It writes flags.last itself,
               in the schema the charter always used: {read_at, flags, promoted}, `promoted` kept 24 h.
               A gh failure leaves that flag in `flags` for the next pass. The entry is {open,
               promoted (the newest 15, notes cut to 80), decision_queue_lines}; a line is
               `<repo> <short SHA> promoted; <repo>/<N> can go ahead` for a promoted flag whose issue,
               or an issue its note names, is open with needs:owner. A board that cannot be read is
               {error} and leaves flags.last alone. Each open flag carries `card_kind` (config#2474): `new` when
               the repo had no flag at the last pass, so a flag raised after the previous one was withdrawn is a
               new card; `replacement` when it replaced a different SHA on a standing card; `standing` otherwise
               (and for every flag on the first pass, with no flags.last). The kind is kept in flags.last while the
               SHA stays open. A `new` card also has `key` `<repo> <sha> <raised-at>` and `new`, false once DIR/wake.seen
               `flag_new` holds the key: it sets needs_model once, reason `flag_new`, and the woken tick reports the
               card (charter step 9). `decision_queue_keys` holds the `<repo> <sha>` of each
               flag that has a line. On a real pass whose host holds the direction lease, tick-prep also runs
               hooks/tick-card-push.py with the open flags: it sends one brrr-notify summary for the `new` and
               `replacement` cards not yet pushed (config#2584), with --open-thread the owner chat, never critical,
               none in owner_quiet_hours, and none while a live `standing_orders` entry holds card pushes
               (config#2719; those cards stay pending until the order is lifted). A push failure is one `cards:` errors line; it never fails the pass.
               A promotion wakes the model only through `promoted_followup`
               (example_conf#1351): a key in decision_queue_keys that DIR/wake.seen `promoted_followup`
               does not hold yet sets needs_model, so a flag wakes once and a promotion with no owner step
               waiting wakes nothing. loop-wake's record is written once the order has gone out, as for
               the link and hygiene wakes.
  t3_link      the WSL2 to homelab T3 link (`t3 environment list --json`, read-only):
               {ok, expires_at, reachable[, problem]}. `ok` is false for an expired or missing
               link. `problem` (expired, missing) sets needs_model once: DIR/wake.seen holds the problem the last woken order carried. Skipped
               on the homelab standby ({skipped}); a t3 that fails is {error}, never an expired link.
               Within TICK_PREP_BOOT_WINDOW_S (default 1200) of this host's boot a failing read or an
               unreachable link is re-read for up to TICK_PREP_LINK_RETRY_S (default 120), every
               TICK_PREP_LINK_RETRY_EVERY_S (default 10), because the tailnet and T3 start late
               (example_conf#1641). One still failing keeps its `errors` line, ending "transient after boot",
               and an unreachable one carries `transient_after_boot: true`; neither wakes the model, and the
               next tick's read clears them. Uptime comes from TICK_PREP_UPTIME_FILE (default /proc/uptime).
  t3_stale     how far behind its channel this host's T3 is (hooks/t3-stale.py, example_conf#1287), on both
               hosts: {host, active, channel, newest, behind_days, threshold_days, stale[, line]}. A host
               at or past T3_STALE_DAYS (default 3) puts its `line` in `errors`, and the first run to find
               it so sends one message (the check keeps its own once-per-crossing record in DIR). It is an
               error line only: never a reason, never needs_model, no model tokens. A check that cannot
               measure is {error} with the same text in `errors`.
  awaiting_ci  the slots in awaiting_ci on this host whose checks have finished (example_conf#1379).
               loop-state cannot see check state and nothing else reads it between model ticks, so a
               slot whose CI finished waited for some other wake (two hours on 14 Nov 2026). The slots
               are read with `directives_effective.py --slots awaiting_ci` (the afk token), kept to
               --host, and each `ci_ref` is read the way the charter's step 13a does: a PR URL with
               `gh pr view <url> --json statusCheckRollup` (every run on the head, so a failed or
               cancelled run is never hidden behind a later passing run of the same job, config#2187),
               a trunk SHA with `gh run list --repo <the
               slot's repo> --commit <sha> --json databaseId,name,status,conclusion,url`, or, for a
               multi-repo slot whose push was in another repo, `owner/repo@sha` read in that repo
               (example_conf#1438). A short SHA (7 to 39 hex) is first expanded with `gh api
               repos/<repo>/commits/<sha> --jq .sha`, because `--commit` matches the full SHA only
               and a short one lists no run (example_conf#1531); one that does not expand is an
               `errors` line saying "short SHA", and stays waiting. A pending check or run leaves the slot waiting, and so does no
               check or run yet for a PR URL or `owner/repo@sha` (CI not started); a bare SHA that
               lists no run at all is an `errors` line (it may be another repo's SHA), and stays waiting.
               The entry is {waiting, done}; a done slot is {issue, thread_id, ci_ref, result green|red,
               failing [{name, url}] (failed/error statuses, failed runs and cancelled runs no same-named run supersedes, any conclusion
               but success, skipped, neutral), key `<issue> <ci_ref>`, new}. `new` is false when
               DIR/wake.seen `awaiting_ci_done` already holds the key. A new done slot sets needs_model
               once, reason `awaiting_ci_done`; loop-wake records the keys once the order has gone
               out. A slot list that cannot be read is {error}; a slot whose checks cannot be read is
               an `errors` line and stays waiting. The woken tick still applies step 13a (infrastructure
               failures, the memory gate, `slot_resume_ci`): this step only finds the finish.
  unflagged    green pushes to `main` that nobody flagged for promotion (example_conf#1428). Only a verified
               slot close raises a flag, so a push from a session outside the slots waited with no card
               until someone noticed. For each deploy repo (the lines of example_hub's promotion-repos.txt:
               TICK_PREP_PROMOTION_REPOS, else that file on example_hub's `deploy` branch read through gh,
               never a local checkout, example_conf#1585) whose `main` is ahead of `deploy` (`compare` says ahead), the
               step lists the repo when it has no open flag at any SHA, and every run of main's newest SHA has finished green (a pending run, no run yet or a
               red one lists nothing: the next poll reads it again; trunk-health owns the red), and
               `deploy...main` changes something that deploys (`scripts/deploy_benefit.py`, example_conf#1554:
               a range touching only `.github/`, tests or READMEs is skipped; an unreadable file list or one
               at GitHub's 300-file cap is kept). A
               diverged deploy is an `errors` line: it cannot be fast-forwarded. A repo with no
               `deploy` branch (a `compare` 404 and a 404 on `branches/deploy`) has never been
               promoted: it is skipped with no `errors` line (example_conf#1484). An archived repo
               (`gh api repos/<r> --jq .archived`) is skipped too, its branches never read; an
               unreadable answer does not skip it (example_conf#1580). The archived flag, `main`'s head and
               what `deploy...main` says are read for every repo in one GraphQL query an owner
               (example_conf#1726), not three REST calls a repo; an owner whose query fails, and a repo the
               answer does not settle (no `main`, a `deploy` GitHub cannot compare), are read the REST way. A repo listed under
               an old and a new owner name is read once, under the first name that answers. The entry is
               {repos: [{repo, sha, short_sha, ahead_by, key `<repo> <sha>`, new}], ahead_no_flag: [{repo, sha,
               short_sha, ahead_by}]}; ahead_no_flag lists every enabled repo whose main is ahead of deploy with no
               open flag, whether or not its checks are green, a slot holds it or the range has deploy benefit, so
               a missed flag is visible in the status block (config#2609). `new` is false when
               DIR/wake.seen `unflagged` already holds the key. A new one sets needs_model once, reason
               `unflagged`; loop-wake records the keys once the order has gone out. Open flags come
               from the flags step, so a board that cannot be read (its error is the flags step's, not
               repeated), or a repo list or slot list that cannot be read, is {error}. The woken tick verifies each one and raises the flag, or holds
               the repo for an owner step (charter step 16a); this step only finds them.
  stale_flag  an open flag that main has moved past (example_conf#1985). `unflagged` used to skip every
               flagged repo, so a flag whose SHA was no longer main's head was never replaced: a merge
               from outside the slots (the owner chat's own merges) left the card offering the older
               SHA. For each deploy repo with an open flag whose SHA is not `main`'s head, when `main`
               is ahead of `deploy` and every run of main's newest SHA finished green, the step lists it
               in `stale_flag.repos`: {repo, flag_sha, short_flag_sha, sha, short_sha, ahead_by,
               key `<repo> <flag_sha> <sha>`, new}, `new` false when DIR/wake.seen `stale_flag` already
               holds the key. A new one sets needs_model once, reason `stale_flag`; loop-wake records the
               keys once the order has gone out. The woken tick replaces the flag with one for the head
               SHA (charter step 16a; a newer flag replaces the older). A running slot holds no repo
               (example_conf#2661): a repo with a running slot is listed like any other. Read only when
               the flags and repo list are readable, as `unflagged`.
  hygiene_answered  an open backlog hygiene batch the owner has answered and the tick has not applied yet
               (example_conf#1824). The batch is an open example_conf issue whose title names "Backlog hygiene
               batch"; it is answered when its latest `owner answered:` comment is newer than its latest
               `hygiene applied:` comment (none counts as older). The tick applies the approved lines and posts
               that comment, so the batch drops out. The entry is {batches: [{issue, url, answered_at,
               applied_at, key `<repo>#<N> <answered-at>`, new}]}; `new` is false when DIR/wake.seen
               `hygiene_answered` already holds the key. A new one sets needs_model once, reason
               `hygiene_answered`; loop-wake records the keys once the order has gone out. A lookup that
               fails is {error} and one `errors` line.
  hygiene_pass  the open backlog hygiene batch's pass state (config#1616). Read from its hygiene:* label, never
               from its comments: the owner-chat flow swaps hygiene:waiting to hygiene:answered. The entry is
               {issue, url, state (waiting|answered|applying), since} for the most recently updated open batch
               carrying one, where `since` is that issue's updatedAt (it moves with the label swap); null when
               none is open; {error} and one `errors` line when the list fails. Sets no reason.
  security_alerts  the open high and critical Dependabot alerts that scripts/dependabot-alerts.py wrote to
               ~/.argus/dependabot-alerts.json (TICK_PREP_SECURITY_ALERTS), as ONE summary entry (example_conf#1894):
               {alerts: [{key `security-summary <hash of the open set>`, count, repos, without_issue, line, new}],
               truncated: 0}. The file holds only open alerts, so every open one counts, however old. `line` is the
               one `CRITICAL:` line the tick sends the owner chat (counts, packages largest first, alerts with no
               issue). `new` is false when DIR/wake.seen `security_alerts` already holds the key, and the key
               changes only when the open set changes, so the backlog is one line and one wake. A new one sets
               needs_model once, reason `security_alert`; loop-wake records the keys once the order has gone out.
               No open alerts is {alerts: []}. A missing or unreadable file is {error} and an `errors` line, never an
               empty set: on wsl2 the file is read from homelab over ssh (TICK_PREP_SSH_HOMELAB), since homelab is the
               host that writes it (config#2009). A failed read on wsl2 names the ssh target and its message.
  approval_cleared  the slots parked for a tool-approval prompt whose prompt has cleared (example_conf#1516).
               The orchestrator parks a worker on a pending approval with the note `approval waiting in T3
               thread <id>` (charter step 12) and nothing watched for the prompt to clear: the worker carried
               on, but its `slot_await_ci` and `slot_report` were refused while the slot stayed parked. The
               parked slots are read with `directives_effective.py --slots parked` (the afk token), kept to
               --host and to that note, and each worker thread's pending runtime requests are counted in this
               host's T3 state (read-only; see TICK_PREP_T3_DB). A count of 0 lists the slot; a count above 0
               leaves it waiting. The entry is {waiting, cleared: [{issue, thread_id, key `<issue> <thread>
               <parked-at>`, new}]}; `new` is false when DIR/wake.seen `approval_cleared` already holds the
               key, so a re-park of the same thread wakes again. A new one sets needs_model once, reason
               `approval_cleared`; loop-wake records the keys once the order has gone out. The count is a
               candidate only: the woken tick re-reads `pendingRequestCount` before it un-parks (the count in
               T3 also covers a subagent's prompt). A slot list or T3 state that cannot be read is {error}.
               The T3 state is opened only when a slot is approval-parked.
  worker_failed  the running slots whose worker thread has failed (example_conf#1655). A worker killed by an
               OOM kill sends no wake: its T3 thread goes `failed` ("Killed: out of memory.") and its slot stays
               `running` until a model tick looks, up to a full cadence (two homelab workers on 23 Nov 2026).
               The running slots are read with `directives_effective.py --slots running` (the afk token), kept
               to the hosts of TICK_PREP_SLOT_HOSTS (default --host), and each worker thread is looked up
               with hooks/t3-thread-failed.py in the state of the host that holds it: this host's T3 state for
               its own slots (`--db`, see TICK_PREP_T3_DB), ssh to the other host for the rest (`BatchMode`,
               5 s connect timeout, TICK_PREP_SSH_HOMELAB / TICK_PREP_SSH_WSL2; the helper runs from that
               host's deploy copy, ~/repos/agent-loop/hooks). A thread is failed when its latest provider
               turn failed, or when a `running` free OpenCode turn was refused on the free usage limit in
               OpenCode's log or database with no later progress in T3 (config#2163). The entry is {checked,
               failed: [{issue, thread_id, host, error, failed_at, key `<issue> <thread> <failed-at>`, new}]};
               a free OpenCode refusal also carries `provider` ("opencode") and `provider_out_until` (ISO UTC),
               and when `new` is true and `--no-state` is not set, tick-prep marks the provider out until that
               retry time via `budget-signals --mark-out`. `new` is false when DIR/wake.seen `worker_failed`
               already holds the key, so the same thread failing again wakes again. Every failed slot puts
               `worker <thread> failed: <error>` in `errors` on every poll until the orchestrator settles the
               slot, so the status card shows it; a new one sets needs_model once, reason `worker_failed`
               (loop-wake records the keys once the order has gone out; hooks/ci-watch.py starts the poll
               within 2 minutes). A host that cannot be read puts a `worker_failed: <host>: <reason>` line in
               `errors` and its slots stay unchecked, never failed. A slot list that cannot be read is {error}.
               Nothing is opened unless a running slot of a watched host has a thread.
  worker_stalled  the running slots whose worker's latest turn is still running, with no new item for 10 minutes
               while another run of the thread is queued behind it (config#2128: a hung turn holds a CI wake in the
               queue, and worker_idle reads only ended turns). The entry is {checked, stalled: [{issue, thread_id,
               host, last_item_at, stalled_minutes, queued_runs, key `<issue> <thread> <last-item-at>`, new}]}; `new`
               is false when DIR/wake.seen `worker_stalled` already holds the key. A new one sets needs_model once,
               reason `worker_stalled`. A host that cannot be read puts a `worker_stalled: <host>: <reason>` line in
               `errors`.
  worker_idle  the running slots whose worker thread has gone quiet with no report (example_conf#1910). A
               resume that moved a slot from awaiting_ci to running sends no message, so a worker that has
               already ended its turn sat idle until someone looked. The same reads as worker_failed (one
               T3 read per host). A slot is idle when its worker's latest provider turn is `completed` or
               `interrupted`, ended more than 10 minutes ago, with no runtime request pending and no report on
               the slot. A running turn, a failed one (worker_failed owns it), a pending prompt, a slot whose
               state is not `running`, and a slot with a report are not idle. With gh, a worker whose open PR
               naming its issue still has a check queued or running is waiting on CI, not idle (config#2130). The entry is {checked, idle:
               [{issue, thread_id, host, last_turn_end, idle_minutes, key `<issue> <thread> <last-turn-end>`,
               new}]}; `new` is false when DIR/wake.seen `worker_idle` already holds the key, so a worker that
               stays idle wakes again only after it has taken a turn since. A new one sets needs_model once,
               reason `worker_idle`; hooks/ci-watch.py starts the poll within 2 minutes, and the tick nudges
               the worker (charter step 13). A host that cannot be read puts a `worker_idle: <host>: <reason>`
               line in `errors` and its slots stay unchecked.
               An idle row also carries `actionable` (config#2474): `pr_merged` when a PR of the issue merged since
               the slot started (the slot's PR URL, else a merged-PR search for `Refs #N`), `blocker_closed` when
               every native blocker of the issue is closed and one closed after the worker's last turn ended, else
               null. An actionable row's key is `<issue> <thread> <last-turn-end> <reason> <30-minute bucket>`, so
               it is `new` again each bucket until the slot is closed or the worker takes a turn: finished work is
               never left on a `new: false` row the model reads as handled. A read that fails is a
               `worker_idle <issue>: ...` line in `errors` and the row stays not actionable; a low gh quota skips
               the reads.
  snoozed     the running and ready slot threads whose T3 thread still carries a snooze (example_conf#1770,
               config#2882: the group planner, not a snooze, now holds a waiting slot worker, so tick-prep never
               snoozes one and lists no parked or awaiting_ci slot). One slot list read (`--slots all`) and one T3
               read per host, as worker_failed: every running or ready slot of a watched host whose thread T3 still
               shows snoozed, so a snooze left by an earlier tick is seen and the thread is unsnoozed once its
               worker runs. Each entry is {issue, thread_id, host, state, wait, blocker_open, snoozed,
               snoozed_until, key `<issue> <thread> <snoozed-until>`}: `state` is the slot's (running or ready);
               `wait` is `none`; `blocker_open` is false; `snoozed_until` is the thread's own T3 snooze. Owner-set,
               handover and power-cycle snoozes are read the same way and never touched by the planner.
               scripts/snooze-waiting-threads.sh turns the list into the plan (keep, unsnooze, none) and the tick
               applies it; it never plans a snooze, a resnooze or a resume. A snoozed thread is waiting, not dead:
               worker_idle skips it, and the closed-issue sweep does not list it as held. A slot list that cannot be
               read is {error}; a host whose T3 state cannot be read is left out with no line of its own (worker_failed
               and worker_idle read the same state and report it). It never sets needs_model (the wake that unblocks a
               slot, awaiting_ci_done or approval_cleared, already wakes the tick), and a snooze is never dropped on a
               failed read.
  settings_drift  whether each environment's live ~/.claude/settings.json lags the tracked envs/<env>/settings.json
               (example_conf#1345; the SessionStart `Settings drift:` line of example_conf#1206 only fires on a host
               that starts a session). Read-only: it runs `scripts/sync-settings.sh <env> --check`, never a sync, at
               most 3 at once, each with a 20 s limit (TICK_PREP_SETTINGS_DRIFT_TIMEOUT). Each host checks what it can
               reach: on wsl2, wsl2 and windows (over /mnt/c) locally and homelab over ssh; on homelab, homelab locally and
               wsl2 and windows over ssh to the WSL2 host (windows is only readable from WSL2). ssh runs with
               BatchMode and a 5 s ConnectTimeout. A host ssh cannot reach (exit 255) is probed once: its first
               environment's answer stands for the others behind it, so a down WSL2 host costs one timeout, not two.
               The entries are {env, verdict ok|drift|skipped|error, keys, line}, in the order above. `drift` carries the differing `keys` ([] for a
               missing live file or a formatting-only difference) and a `line` that names the owner step
               (`Settings drift: <env> (<keys>). Owner step, run on <host>: bash ~/repos/agent-loop/scripts/sync-settings.sh
               <env>`). `skipped` is an unreachable host (example_conf#1528: a laptop that is away is not degradation): reason
               `unreachable`, a `line` `skipped: unreachable (<ssh message>)`, no `errors` line. DIR/settings-drift.json
               keeps when the first poll found each ssh target down; once it has been down more than 24 hours
               (SETTINGS_UNREACHABLE_AFTER) its entries are `error` again, `unreachable for N hours: ...`, one `errors`
               line each, and a poll that reaches the host clears the record. `error` (that, a timeout, a live file the
               script cannot compare) is never drift: its reason is the `line` and `error`, and one `errors` line.
               It never sets needs_model: the tick forwards a drift line to the owner as an owner step.
  ghost_assignments  open `mode:afk` issues assigned to the owner that no loop-state slot holds, in any state
               (example_conf#1530). `queue --takeable` treats an issue as claimed only while a slot holds it, so
               an assignee left behind by a slot that ended without the issue closing (`slot_free`, a handover
               give, a freed `failed` report) is a leftover. The step reads `directives_effective.py --slots all`,
               takes the rows idle for more than 30 minutes (`updated_at`; the gap protects a launch in progress,
               where the assignment comes before `slot_start`), and for each, at most 10 a poll and one a second
               (TICK_PREP_GHOST_PACE seconds), runs `gh issue edit --remove-assignee deanjstone` and then comments
               with the reason. The entry is {unassigned: [refs], found, remaining[, dry_run]}; `remaining` waits
               for the next poll. A failed unassign is one `errors` line and no comment; a backlog or slot list
               that cannot be read is {error} and changes nothing. --no-state only counts `found`. It never sets
               needs_model.
  rate_limit   the shared gh token's REST core quota (example_conf#1610). One token's 5,000/h is spent by the
               tick, every slot worker, the owner chat, subagents and Monitor loops, and on 22 Nov 2026 it ran out
               and stalled the tick. The step reads `gh api rate_limit` (it costs no core quota) once, first, and
               below TICK_PREP_RATE_FLOOR (default 500) skips the reads that can wait: map_close, trunk_health,
               ghost_assignments and the promotion step (unflagged, stale_flag) each become
               {skipped: "rate_limit"}. The backlog rows, the flag watch
               and awaiting_ci still run, since they keep a slot moving. The entry is {remaining, limit, reset,
               floor, low, skipped, line}; `line` is the status text ("GitHub core quota low: 120 of 5000 left,
               resets 11:37 AEDT; skipped map_close, ...") and is only in the order when `low`. A quota that cannot
               be read is {error}, never a skip, and the steps run as before. It never sets needs_model and adds no
               `errors` line: a skipped step is the quota doing its job, not a failure. Do the skipped step by hand
               only after the quota is back (`reset`).
               Each pass (not --no-state) also appends one JSON line to DIR/gh-quota.log (example_conf#1698): {at,
               caller, auth, remaining, limit, used, reset, floor, low, skipped, gh_calls, calls, other_calls}
               (auth: app, loop-token or login: whose quota the pass spent, example_conf#1704), or {error}
               in place of the figures when the quota could not be read. `calls` counts this pass's own gh calls by
               kind ("gh pr view", "gh api"); `other_calls` counts its other commands (the backlog reader, which
               makes gh calls of its own). A work order keeps only the latest quota, so this is how to say later
               whether the floor fired and what one pass cost; scripts/gh-quota-report.sh reads it. A pass whose
               `gh api` reads went through the conditional-request cache (hooks/gh_etag.py, example_conf#1726)
               also carries `http`: {status: requests} of its HTTP requests, where a 200 cost one core request and
               a 304 cost none.
  hygiene_due  true on the first poll after the most recent Wednesday or Sunday 10:00 Sydney while
               DIR/hygiene.last is missing, unreadable or older than that slot, so a missed day catches up
               on the next eligible poll (example_conf#1445). False inside the 00:30-05:00 Sydney quiet
               window. It sets needs_model at most once per 6 hours (wake.seen `hygiene_woke_at`), so a
               gated tick does not wake every poll. Only the thread that holds the direction lease starts the
               child, on either host (example_conf#1355): false when the last answer loop-wake saved in
               DIR/direction.json was a quiet primary_alive or not_holder; a missing record counts as holding.
  overnight    the overnight review's daily wake (example_conf#1510). From 04:00 Sydney, once the homelab
               session-tasks run has written its `=== heartbeat (` block to ~/.argus/session-tasks-daily-logs/<date>.log
               (read locally on homelab, over ssh to it from WSL2), the entry is due and `new` unless wake.seen
               `overnight` already holds `overnight <date>`; a new one sets needs_model once, reason `overnight`,
               and loop-wake records the key and the pass time (`overnight_at`) once the order has gone out. With no
               heartbeat it waits quietly (a run still going, an unreachable homelab) until 09:00, then wakes anyway
               with the heartbeat part in error; from 12:00 a day with none is left to the run's failure notifier.
               Only the thread holding direction runs it ({skipped: not_holder} otherwise). A date is also not new when
               homelab's shared record (~/.argus/loop-wake/overnight.seen, hooks/overnight_seen.py: read over ssh from
               WSL2) holds it, so a failover and reclaim never reviews one date twice; a record that cannot be read waits
               like an unreachable run log. The entry is {date, key,
               due, new[, since, heartbeat, consolidation, briefing_flags, stars, captures]}, the parts read only
               when due, each one `{error}` on its own failure (also one `errors` line) so the woken tick does that
               part by hand:
                 heartbeat       {lines, total, log}: the ❌ and ⚠️ lines of the run's last heartbeat and the run-log path
                 consolidation   {pr, url, created_at, open_findings} for the open memory-consolidation PR in
                                 deanjstone/example_memory ({pr: null} when none); open findings are manifest entries
                                 proposed or needs-judgment, as hooks/carryover-signal.sh counts them
                 briefing_flags  {items: [{title, url, reason}], total} from the `ops` rows with `section: "flagged"`
                                 of today's briefing on the ops hub (example_conf#1511)
                 stars           {repos: [{repo, url, description, starred_at}], total} the owner starred since `since`
                 captures        {files, total}: capture files in the inbox (TICK_PREP_CAPTURE_DIR, default
                                 ~/example_memory/00.INBOX) changed since `since`
               `since` is wake.seen `overnight_at`, else 24 hours before now. Below the rate_limit floor the gh
               parts (consolidation, stars) are {skipped: "rate_limit"}.

The work order is JSON, mode 600, small (titles cut to 120 characters, both lists capped):

  {version, gathered_at, needs_model, reasons, wave_check, map_close, trunk_health, flags, hygiene_answered,
   awaiting_ci, approval_cleared, security_alerts, worker_failed, worker_idle, snoozed, ghost_assignments, unflagged,
   stale_flag, overnight, t3_link, t3_stale, settings_drift,
   rate_limit, hygiene_due, errors}

`needs_model` is true, with `reasons` naming why, only when a step found something to judge or
close (wave_check, map_close, a new trunk_health fail, a t3_link problem, hygiene_due, promoted_followup,
awaiting_ci_done, approval_cleared, security_alert, worker_failed, worker_idle, unflagged, stale_flag, hygiene_answered, overnight). The T3
updater is no work-order step: only the host timers run it, in the quiet window (example_conf#1286).
The only state this script writes is
flags.last and the small seen files (--no-state turns that off, for a dry run). The caller advances
wave-check.since, trunk-health.seen and wake.seen once the work order has gone out with a wake (or found
nothing to hand over).

Settings (environment; the test seams):
  TICK_PREP_BACKLOG  command run as `<cmd> rows` (default: python3 backlog-labels.py beside this file)
  TICK_PREP_GH       gh binary (default: gh)
  TICK_PREP_ORGS     the orgs whose repos count as the owner's, space separated (default: acme-org; empty: none)
  TICK_PREP_TRUNK_HEALTH  command run as `<cmd> <owner/repo> <since-iso>` (default: ../scripts/trunk-health.sh)
  TICK_PREP_SLOTS    command run as `<cmd> --slots awaiting_ci` (and `all`, `running`, `parked`), printing loop-state's slot_list result (default:
                     python3 directives_effective.py beside this file)
  TICK_PREP_SLOT_HOSTS  the hosts whose awaiting_ci slots wake this host, comma-separated (default: --host). The
                     WSL2 lease holder sets wsl2,homelab, since it launches the homelab slots too.
  TICK_PREP_NO_ETAG  non-empty: every `gh api` read goes straight to gh, with no conditional request (example_conf#1726);
                     the cache is also off for any TICK_PREP_GH other than the default `gh`. GH_ETAG_DIR and
                     GH_ETAG_CALLER are hooks/gh_etag.py's (its header).
  TICK_PREP_RATE_FLOOR  the core quota below which the skippable gh reads are left out (default 500; 0 never skips)
  TICK_PREP_GHOST_PACE  seconds between two ghost_assignments unassigns (default 1)
  ARGUS_CONFIG_GH_APP_ORG_LOOP_ID/_PRIVATE_KEY (acme-org), ARGUS_CONFIG_GH_APP_PERS_LOOP_ID/_PRIVATE_KEY
                     (deanjstone), and the old single ARGUS_CONFIG_GH_APP_ID/_PRIVATE_KEY pair as the fallback: the loop's
                     GitHub Apps (example_conf#1704, #1806). When a pair is available (the env, else ~/.argus/private/<KEY>),
                     each gh call of this pass, and of ci-watch.py, gets the App's installation token for the owner it names
                     (hooks/gh-app-token.sh picks the owner's pair, mints and caches it), so the loop spends the App's own quota. A call with no token to use keeps the token below, then the host's login.
  ARGUS_CONFIG_GH_LOOP_TOKEN  the loop's second gh token (a machine user's: GitHub's limit is per user), else the
                     first line of GH_LOOP_TOKEN_FILE (default ~/.argus/private/ARGUS_CONFIG_GH_LOOP_TOKEN). When set, every gh call
                     of this pass, and of ci-watch.py, uses it as GH_TOKEN (example_conf#1698); hooks/gh-loop-env.sh does
                     the same for the shell scripts. Unset: the caller's own token, as before.
  TICK_PREP_LEDGER_LINES  the most lines <state>/gh-quota.log keeps (default 5000)
  TICK_PREP_T3_DB    this host's T3 state database, opened read-only (default: $T3CODE_HOME/userdata/statev2.sqlite,
                     $T3CODE_HOME defaulting to ~/.t3)
  TICK_PREP_OPENCODE_LOG / TICK_PREP_OPENCODE_DB  OpenCode log and DB paths passed locally to hooks/t3-thread-failed.py
                     (default: OPENCODE_LOG_PATH / OPENCODE_DB_PATH or ~/.local/share/opencode/)
  TICK_PREP_BUDGET_SIGNALS  budget-signals binary used to mark a refused provider out (default: budget-signals on PATH,
                     ~/.local/bin/budget-signals, or ../envs/wsl2/bin/budget-signals)
  TICK_PREP_OPENCODE_RETRY_MS  fallback retry window in ms when an OpenCode free-limit refusal carries no retryAfterMs
                     (default: OPENCODE_LIMIT_HOLD_MINUTES * 60000, else 3600000 = 60 min)
  TICK_PREP_PROMOTION_REPOS  the deploy repo list file, one owner/name per line, # comments (default: none; the
                     list is read from acme-org/example_hub's `deploy` branch through gh)
  TICK_PREP_T3_STALE command run as `<cmd> --state-dir DIR --host H --now ISO [--no-state]` (default: python3
                     t3-stale.py beside this file; its own seams are in its header)
  TICK_PREP_SYNC_SETTINGS  command run as `<cmd> <env> --check` for a locally readable environment (default:
                     bash ../scripts/sync-settings.sh); TICK_PREP_SSH the ssh command (default ssh) and
                     TICK_PREP_SSH_HOMELAB / TICK_PREP_SSH_WSL2 its host aliases (default homelab / wsl)
  TICK_PREP_SESSION_LOGS  the session-tasks run-log directory read on homelab (default ~/.argus/session-tasks-daily-logs)
  TICK_PREP_BRIEFING command run as `<cmd> <YYYY-MM-DD>` printing that day's briefing JSON (default: GET /briefings/<date>
                     on the notice board URL below, with its token)
  TICK_PREP_CAPTURE_DIR  the capture inbox (default ~/example_memory/00.INBOX)
  TICK_PREP_OVERNIGHT_FROM_HOUR  the Sydney hour the overnight step starts (default 4); tests set 24 to leave it off
  TICK_PREP_OVERNIGHT_SEEN  the file homelab keeps the shared `overnight <date>` keys in (see hooks/overnight_seen.py)
  TICK_PREP_T3       the t3 binary (default: t3 on PATH, else the active version under ~/.t3/runtime)
  TICK_PREP_CARD_PUSH  command run as `<cmd> --state-dir DIR --now ISO [--directives FILE]` with the open flags as
                     JSON on stdin, for the promotion-card push (default: python3 tick-card-push.py beside this file)
  NOTICE_BOARD_URL   the board (default: https://<homelab tailnet name>, as hooks/sample_board-client.mjs; on
                     --host homelab with neither set, the local board at http://127.0.0.1:3790, or
                     TICK_PREP_LOCAL_BOARD_URL);
                     NOTICE_BOARD_TOKEN or NOTICE_BOARD_TOKEN_FILE (default ~/.argus/sample_board/token)
  LOOP_WAKE_HOST     the default for --host (default wsl2)
"""
import argparse
import base64
import binascii
import hashlib
import http.client
import json
import os
import re
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "scripts"))
import deploy_benefit  # noqa: E402  (scripts/deploy_benefit.py: shared with promo-flag-check.sh, example_conf#1554)
import directives_effective  # noqa: E402  (beside this file: the same parser loop-wake reads the directives with)
import overnight_seen  # noqa: E402  (beside this file: the record of overnight dates both hosts see, example_conf#1510)
import gh_etag  # noqa: E402  (beside this file: `gh api` GET with conditional requests, example_conf#1726)

def _settings_file_path():
    configured = os.environ.get("AGENT_LOOP_SETTINGS", "").strip()
    return configured or str(Path.home() / ".config" / "agent-loop" / "settings.env")


def _read_settings_file(path):
    values = {}
    try:
        content = Path(path).read_text(encoding="utf-8")
    except OSError:
        return values
    for raw_line in content.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        if k and v:
            values[k] = v
    return values


def require_setting(key):
    val = os.environ.get(key, "").strip()
    if val:
        return val
    path = _settings_file_path()
    val = _read_settings_file(path).get(key, "").strip()
    if val:
        return val
    raise RuntimeError(
        "Missing required setting {}: set {}=<value> in {} (see settings.example.env) or in the environment".format(
            key, key, path
        )
    )


STEP_TIMEOUT_SECONDS = 120
WAVE_CAP = 10
TOPUP_CAP = 5
TOPUP_SEEN_DAYS = 7
MAP_CAP = 5
TITLE_CAP = 120
DEFAULT_LOOKBACK = timedelta(hours=24)
HEALTH_WINDOW = timedelta(days=14)
HEALTH_PARALLEL = 4
HEALTH_TIMEOUT_SECONDS = 180
REPORT_CAP = 2000
REPORT_BUDGET = 6000
LINE_CAP = 300
BOARD_TIMEOUT_SECONDS = 15
LOCAL_BOARD_URL = "http://127.0.0.1:3790"
PROMOTION_REPOS_PATH = require_setting("AGENT_LOOP_PROMOTION_REPOS_PATH")
COMPARE_FILES_CAP = 300
PROMOTED_KEEP = timedelta(hours=24)
PROMOTED_SHOWN = 15
QUEUED_STUCK = timedelta(minutes=30)
NOTE_CAP = 80
QUEUE_REF_CAP = 8
LINK_LABEL = "homelab"
GHOST_CAP = 10
RATE_FLOOR = 500
LEDGER_LINES = 5000
RATE_SKIPPED = ("map_close", "trunk_health", "ghost_assignments", "unflagged", "stale_flag")
GHOST_GAP = timedelta(minutes=30)
GHOST_COMMENT = (
    "Unassigned by tick-prep: no loop-state slot holds this issue, so the assignee was a leftover "
    "from a slot that ended without the issue closing (example_conf#1530). It is takeable again.\n")
OVERNIGHT_FROM_HOUR = 4
OVERNIGHT_GIVE_UP_FROM = 9
OVERNIGHT_GIVE_UP_UNTIL = 12
OVERNIGHT_LOG_TAIL = 20000
OVERNIGHT_LIST_CAP = 10
OVERNIGHT_CONSOLIDATION_REPO = require_setting("AGENT_LOOP_MEMORY_REPO")
OVERNIGHT_CONSOLIDATION_BRANCH = "memory-consolidation"
BRIEFING_FLAGGED_SECTION = "flagged"
HEARTBEAT_HEAD = "=== heartbeat ("
CAPTURE_NAME = re.compile(r"_capture-\d+|-capture_\d+")
SETTINGS_DRIFT_TIMEOUT_SECONDS = 20
SETTINGS_DRIFT_ENVS = {"wsl2": ("wsl2", "windows", "homelab"), "homelab": ("homelab", "wsl2", "windows")}
SETTINGS_OWNER_HOST = {"wsl2": "WSL2", "windows": "WSL2", "homelab": "homelab"}
# The deploy copy's directory name under ~/repos on the other hosts, as their shell expands it
# (example_conf#1403): the old name until the repo is renamed, then `config`. The same name
# scripts/config-root.sh resolves; the remote hosts are not probed, so the override is the switch.
CONFIG_REMOTE_DIRNAME = require_setting("ARGUS_CONFIG_DIRNAME")
SETTINGS_REMOTE_SCRIPT = "~/repos/{}/scripts/sync-settings.sh".format(CONFIG_REMOTE_DIRNAME)
THREAD_FAILED_REMOTE_SCRIPT = "~/repos/{}/hooks/t3-thread-failed.py".format(CONFIG_REMOTE_DIRNAME)
THREAD_FAILED_TIMEOUT_SECONDS = 30
# A worker is idle for worker_idle once its latest turn has ended this long ago (example_conf#1910).
IDLE_SECONDS = 600
# CheckRun statuses that mean a check has not finished (config#2130): a worker waiting on them is not idle.
PENDING_CHECK_STATUSES = ("QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED")
# An idle worker whose PR merged or whose blocker closed is raised again every this long until its slot is closed
# or resumed (config#2474): it is finished work, and a tick that handed it to nobody left it for 70 minutes.
IDLE_REWAKE_SECONDS = 1800
# A running worker whose active run has produced no new item for this long, while another run queues behind it,
# is stalled (acme-org/config#2128): its turn hung and the CI wake waits behind it.
STALLED_SECONDS = 600
# A host that does not answer ssh is skipped, not an error (a laptop that is away is not degradation,
# example_conf#1528); it becomes an error once it has been unreachable this long.
SETTINGS_UNREACHABLE_AFTER = timedelta(hours=24)
SSH_FAILED = 255
SHORT_SHA = re.compile(r"^[0-9a-f]{4,39}$")
LINK_BOOT_WINDOW_SECONDS = float(os.environ.get("TICK_PREP_BOOT_WINDOW_S", "1200"))
LINK_RETRY_SECONDS = float(os.environ.get("TICK_PREP_LINK_RETRY_S", "120"))
LINK_RETRY_EVERY_SECONDS = float(os.environ.get("TICK_PREP_LINK_RETRY_EVERY_S", "10"))
HYGIENE_DAYS = (2, 6)
HYGIENE_FROM_HOUR = 10
HYGIENE_QUIET_FROM = (0, 30)
HYGIENE_QUIET_UNTIL = (5, 0)
HYGIENE_REWAKE = timedelta(hours=6)
HYGIENE_BATCH_REPO = require_setting("AGENT_LOOP_CONFIG_REPO_OLD")
HYGIENE_BATCH_TITLE = "backlog hygiene batch"
HYGIENE_BATCH_LIMIT = 50
ANSWER_LINE = re.compile(r"^\s*owner answered:", re.IGNORECASE)
HYGIENE_APPLIED_LINE = re.compile(r"^\s*hygiene applied:", re.IGNORECASE)
HYGIENE_LABEL_PREFIX = "hygiene:"
HYGIENE_STATES = ("waiting", "answered", "applying")
FAILING_SHOWN = 10
APPROVAL_NOTE = "approval waiting in T3 thread"
SECURITY_SEVERITIES = ("high", "critical")
SECURITY_PACKAGES_SHOWN = 5
RUN_PASSED = ("success", "skipped", "neutral")
CROSS_REPO_TARGET = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
SYDNEY = ZoneInfo("Australia/Sydney")
OWNER = require_setting("AGENT_LOOP_GH_OWNER")
# Orgs whose repos are the owner's too (example_conf#1464): `gh repo list <owner>` no longer lists a
# repo moved to the org. Unset uses AGENT_LOOP_GH_ORG, a value replaces it, an empty value means none.
ORGS = (os.environ["TICK_PREP_ORGS"] if "TICK_PREP_ORGS" in os.environ else require_setting("AGENT_LOOP_GH_ORG")).split()
RENAMED_REPOS = {
    require_setting("AGENT_LOOP_CONFIG_REPO_OLD").partition("/")[2]: require_setting("AGENT_LOOP_CONFIG_REPO_NEW").partition("/")[2]
}
ISSUE_REF = re.compile(r"(?:(?P<owner>[A-Za-z0-9_.-]+)/)?(?P<name>[A-Za-z][A-Za-z0-9_.-]*)(?:#|/)(?P<number>\d+)")


class StepError(Exception):
    """A step could not run; the message is the reason put in the work order."""


def parse_time(text):
    value = datetime.fromisoformat(text.strip().replace("Z", "+00:00"))
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def iso(value):
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


CALLS = {}
OTHER_CALLS = {}


def loop_token():
    """The loop's second gh token, or "" (see ARGUS_CONFIG_GH_LOOP_TOKEN above): the env var, else the first line of its file."""
    token = os.environ.get("ARGUS_CONFIG_GH_LOOP_TOKEN", "").strip()
    if not token:
        path = os.environ.get("GH_LOOP_TOKEN_FILE") or str(Path.home() / ".argus" / "private" / "ARGUS_CONFIG_GH_LOOP_TOKEN")
        try:
            with open(path) as handle:
                token = handle.readline().strip()
        except OSError:
            token = ""
    return "".join(token.split())


HOOKS = Path(__file__).resolve().parent
AUTH = "login"
APP_ENABLED = False
APP_TOKENS = {}


def app_configured():
    """True when the loop's GitHub App id and private key are available (hooks/gh-app-token.sh --configured)."""
    try:
        return subprocess.run(["bash", str(HOOKS / "gh-app-token.sh"), "--configured"], capture_output=True,
                              check=False, timeout=15).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def apply_loop_token():
    """Make every gh this process starts use the loop's own quota (example_conf#1698, #1704).

    The static loop token, when there is one, becomes GH_TOKEN. With a GitHub App configured, every gh call
    that run() makes also gets the App's installation token for the owner the call names; the static token and
    then the host's login stay the fallback. AUTH says which of app, loop-token or login the pass used.
    """
    global AUTH, APP_ENABLED
    token = loop_token()
    if token:
        os.environ["GH_TOKEN"] = token
    APP_ENABLED = app_configured()
    AUTH = "app" if APP_ENABLED else ("loop-token" if token else "login")


def call_owner(args):
    """The owner a gh call names (-R/--repo, an api path repos/<owner>/..., a github.com URL), the default owner
    when it names none, None for a user-scoped api call that only the caller's own login can answer.
    Mirrors hooks/gh-loop.sh, which the shell scripts use."""
    previous = ""
    for arg in args:
        if previous in ("-R", "--repo"):
            return owner_of_repo(arg)
        if arg.startswith("--repo="):
            return owner_of_repo(arg[len("--repo="):])
        for prefix in ("repos/", "/repos/"):
            if arg.startswith(prefix):
                return arg[len(prefix):].split("/", 1)[0]
        if arg.startswith("https://github.com/"):
            return arg[len("https://github.com/"):].split("/", 1)[0]
        if args[:1] == ["api"] and (arg == "user" or arg.startswith("user/") or arg.startswith("user?")):
            return None
        previous = arg
    return os.environ.get("GH_LOOP_DEFAULT_OWNER") or require_setting("AGENT_LOOP_GH_ORG")


def owner_of_repo(value):
    parts = value.split("/")
    return parts[1] if len(parts) >= 3 else parts[0]


def app_token(owner):
    """The App's installation token for `owner`, minted and cached by hooks/gh-app-token.sh, or "" when there is none."""
    key = owner.lower()
    if key not in APP_TOKENS:
        try:
            done = subprocess.run(["bash", str(HOOKS / "gh-app-token.sh"), owner], capture_output=True, text=True,
                                  check=False, timeout=60)
            APP_TOKENS[key] = done.stdout.strip() if done.returncode == 0 else ""
        except (OSError, subprocess.TimeoutExpired):
            APP_TOKENS[key] = ""
    return APP_TOKENS[key]


def gh_env(command, args, owner=None):
    """The environment for one command: the App's token for the owner a gh call names (`owner` says it when the
    arguments cannot, as a GraphQL query's do not), else None (inherit)."""
    if not APP_ENABLED or os.path.basename(shlex.split(command)[0]) != "gh":
        return None
    owner = owner or call_owner(args)
    token = app_token(owner) if owner else ""
    if not token:
        return None
    env = dict(os.environ)
    env["GH_TOKEN"] = token
    return env


def count_call(command, args):
    """Tally one command by kind. `gh api rate_limit` costs no core quota and is not counted."""
    name = os.path.basename(shlex.split(command)[0])
    if name != "gh":
        OTHER_CALLS[name] = OTHER_CALLS.get(name, 0) + 1
        return
    if args[:2] == ["api", "rate_limit"]:
        return
    kind = ("gh api graphql" if args[:2] == ["api", "graphql"] else "gh api") if args[:1] == ["api"] \
        else " ".join(["gh"] + args[:2])
    CALLS[kind] = CALLS.get(kind, 0) + 1


def cached_api(command, args, owner):
    """(stdout) of a plain `gh api` GET through the conditional-request cache (example_conf#1726), or None when the
    call is not one: only the default `gh` is cached, so a test's stub and TICK_PREP_NO_ETAG see gh as before.
    Raises StepError as run() does."""
    if command != "gh" or os.environ.get("TICK_PREP_NO_ETAG"):
        return None
    env = gh_env(command, args, owner) or dict(os.environ)
    result = gh_etag.api_get(["gh"], args, env=env)
    if result is None:
        return None
    code, out, err = result
    if code != 0:
        lines = err.strip().splitlines()
        raise StepError("gh exited {}: {}".format(code, lines[-1] if lines else "no message"))
    return out


def run(command, args, owner=None):
    """stdout of `command args`, or StepError with the first stderr line."""
    count_call(command, args)
    cached = cached_api(command, args, owner)
    if cached is not None:
        return cached
    try:
        done = subprocess.run(shlex.split(command) + args, capture_output=True, text=True,
                              check=False, timeout=STEP_TIMEOUT_SECONDS, env=gh_env(command, args, owner))
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise StepError("{}: {}".format(os.path.basename(shlex.split(command)[0]), exc))
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        raise StepError("{} exited {}: {}".format(os.path.basename(shlex.split(command)[0]), done.returncode,
                                                  lines[-1] if lines else "no message"))
    return done.stdout


def read_rows(backlog):
    try:
        rows = json.loads(run(backlog, ["rows", "--map-bodies"]))
    except ValueError as exc:
        raise StepError("backlog rows were not JSON: {}".format(exc))
    if not isinstance(rows, list):
        raise StepError("backlog rows were not a list")
    return rows


def ref_of(row):
    return "{}#{}".format(row["repo"], row["number"])


def not_yet_due(row, now):
    """True while a `Not before:` marker is in the future or unreadable (backlog-labels.py reads it the same way)."""
    value = row.get("not_before")
    if value is None:
        return False
    try:
        return parse_time(str(value)) > now
    except ValueError:
        return True


def w1_actionable(row, now):
    """A row that fills a place in W1: unblocked, not a map child, no `Not before` still ahead (example_conf#1398)."""
    return (not any(b.get("state") == "OPEN" for b in row.get("blocked_by") or [])
            and not row.get("parent_is_map") and not not_yet_due(row, now))


def keeps_w1_at_cap(row):
    """A new W1 filing that stays in W1 whatever the cap: a bug, a `steer:next` issue or an incident."""
    labels = row.get("labels") or []
    return (bool(row.get("is_bug")) or row.get("type") == "bug" or "type:bug" in labels or "steer:next" in labels
            or any("incident" in str(label).lower() for label in labels))


def topup_candidates(rows, now, seen, room):
    """The oldest actionable W2 issues to promote into `room` free places: at most TOPUP_CAP, none proposed before."""
    pool = []
    for row in rows:
        if row.get("wave") != "W2" or "wave:held" in (row.get("labels") or []) or not w1_actionable(row, now):
            continue
        if ref_of(row) in seen:
            continue
        try:
            pool.append((parse_time(row["created_at"]), row))
        except (KeyError, ValueError):
            continue
    pool.sort(key=lambda pair: (pair[0], pair[1]["repo"], pair[1]["number"]))
    return [{"ref": ref_of(row), "title": str(row.get("title", ""))[:TITLE_CAP], "created_at": row["created_at"],
             "url": row.get("url", "")} for _, row in pool[:max(0, min(room, TOPUP_CAP))]]


def wave_check(rows, since, now, w1_cap=None, topup_seen=()):
    fresh = []
    for row in rows:
        if row.get("wave") == "Held" or "wave:held" in (row.get("labels") or []):
            continue
        try:
            created = parse_time(row["created_at"])
        except (KeyError, ValueError):
            continue
        if created >= since:
            fresh.append((created, row))
    fresh.sort(key=lambda pair: (pair[0], pair[1]["repo"], pair[1]["number"]))
    over = set()
    cap = None
    if w1_cap is not None:
        # Each new W1 filing takes a place while there is one, oldest first; the rest are over the cap.
        # A bug, steer:next or incident stays and takes a place anyway.
        w1 = [r for r in rows if r.get("wave") == "W1" and "wave:held" not in (r.get("labels") or []) and w1_actionable(r, now)]
        fresh_refs = {ref_of(row) for _, row in fresh}
        taken = sum(1 for r in w1 if ref_of(r) not in fresh_refs)
        for _, row in fresh:
            if row.get("wave") != "W1" or not w1_actionable(row, now):
                continue
            if taken < w1_cap or keeps_w1_at_cap(row):
                taken += 1
            else:
                over.add(ref_of(row))
        cap = {"limit": w1_cap, "actionable": len(w1), "overflow": len(over), "free": max(0, w1_cap - (len(w1) - len(over)))}
    issues = []
    for _, row in fresh[:WAVE_CAP]:
        issue = {"ref": ref_of(row), "title": str(row.get("title", ""))[:TITLE_CAP], "wave": row.get("wave", ""),
                 "labels": row.get("labels") or [], "created_at": row["created_at"], "url": row.get("url", "")}
        if cap is not None:
            issue["over_cap"] = ref_of(row) in over
        issues.append(issue)
    order = {"since": iso(since), "now": iso(now), "issues": issues, "truncated": max(0, len(fresh) - WAVE_CAP)}
    if cap is not None:
        order["cap"] = cap
        order["topup"] = topup_candidates(rows, now, set(topup_seen), cap["free"])
    return order


def read_w1_cap(directives_file, now, errors):
    """The `w1_cap` of the effective directives (None when the key is absent, or when they cannot be read)."""
    if not directives_file:
        return None
    try:
        entry = directives_effective.load_entry(directives_file)
        data, _, _ = directives_effective.effective(directives_effective.entry_data(entry), now)
    except ValueError:
        return None  # trunk_health reports an unreadable file once; a second error line here would only repeat it
    cap = data.get("w1_cap")
    if cap is None:
        return None
    if not isinstance(cap, int) or isinstance(cap, bool) or cap < 1:
        errors.append("wave_check: w1_cap must be a positive whole number, got {!r}".format(cap))
        return None
    return cap


def read_topup_seen(state_dir, now):
    """The refs proposed for top-up within TOPUP_SEEN_DAYS, from <state>/wave-topup.seen ({ref: ISO time})."""
    seen = {}
    for ref, when in read_json_file(Path(state_dir) / "wave-topup.seen").items():
        try:
            if now - parse_time(str(when)) < timedelta(days=TOPUP_SEEN_DAYS):
                seen[ref] = str(when)
        except ValueError:
            continue
    return seen


def record_topup(state_dir, now, seen, topup, errors):
    """Remember what this pass proposed, so a promotion the owner undoes is not proposed again."""
    if not topup:
        return
    merged = dict(seen)
    merged.update({t["ref"]: iso(now) for t in topup})
    try:
        write_private(Path(state_dir) / "wave-topup.seen", json.dumps(merged, indent=1) + "\n")
    except OSError as exc:
        errors.append("wave-topup.seen: {}".format(exc))


ISSUE_URL_REF = re.compile(r"https://github\.com/([\w.-]+)/([\w.-]+)/issues/(\d+)")
ISSUE_SLUG_REF = re.compile(r"(?<![\w/.-])([\w.-]+)/([\w.-]+)#(\d+)\b")
ISSUE_BARE_REF = re.compile(r"(?<![\w/&#.-])#(\d+)\b")
BODY_REF_CAP = 60


def body_issue_refs(body, repo):
    """The (repo, number) issues a map body names, in order, once each: `owner/repo#N`, an issues URL,
    or a bare `#N` (the map's own repo). `argus/1075` style shorthand is not a reference."""
    seen, refs = set(), []
    found = [(m.start(), (m.group(1) + "/" + m.group(2), int(m.group(3)))) for m in ISSUE_URL_REF.finditer(body)]
    found += [(m.start(), (m.group(1) + "/" + m.group(2), int(m.group(3)))) for m in ISSUE_SLUG_REF.finditer(body)]
    found += [(m.start(), (repo, int(m.group(1)))) for m in ISSUE_BARE_REF.finditer(body)]
    for _, ref in sorted(found):
        key = (ref[0].lower(), ref[1])
        if key not in seen:
            seen.add(key)
            refs.append(ref)
    return refs


def canonical(issue):
    """(repo, number) from an issue's REST JSON, so a renamed or moved repo compares equal."""
    return ("/".join(str(issue["repository_url"]).rstrip("/").split("/")[-2:]).lower(), int(issue["number"]))


def open_unlinked_refs(body, row, gh):
    """The open issues the map `body` names that are not among the map's sub-issues: open work a
    transfer or a hand-written body kept off the map's native children (example_conf#1460).
    A reference that does not exist (404) or is a pull request is not an issue. Raises StepError
    when a reference or the sub-issue list cannot be read."""
    refs = [ref for ref in body_issue_refs(body, row["repo"]) if (ref[0].lower(), ref[1]) != (row["repo"].lower(), int(row["number"]))]
    if len(refs) > BODY_REF_CAP:
        raise StepError("the body names {} issues, more than the {} it checks".format(len(refs), BODY_REF_CAP))
    open_refs = []
    for repo, number in refs:
        try:
            issue = json.loads(run(gh, ["api", "repos/{}/issues/{}".format(repo, number)]))
        except StepError as exc:
            if "404" in str(exc) or "Not Found" in str(exc):
                continue
            raise StepError("could not read {}#{}: {}".format(repo, number, exc))
        except ValueError as exc:
            raise StepError("could not read {}#{}: {}".format(repo, number, exc))
        if issue.get("pull_request") or issue.get("state") != "open":
            continue
        try:
            open_refs.append(canonical(issue))
        except (KeyError, TypeError, ValueError) as exc:
            raise StepError("could not read {}#{}: {}".format(repo, number, exc))
    if not open_refs:
        return []
    try:
        pages = json.loads(run(gh, ["api", "repos/{}/issues/{}/sub_issues".format(row["repo"], row["number"]), "--paginate", "--slurp"]))
        children = {canonical(child) for page in pages for child in (page if isinstance(page, list) else [page])}
    except (StepError, ValueError, KeyError, TypeError) as exc:
        raise StepError("could not read the sub-issues: {}".format(exc))
    return ["{}#{}".format(repo, number) for repo, number in open_refs if (repo, number) not in children]


def map_close(rows, gh, errors):
    candidates, held, skipped = [], [], 0
    for row in rows:
        if "wayfinder:map" not in (row.get("labels") or []):
            continue
        ref = ref_of(row)
        total = row.get("sub_issues_total")
        completed = row.get("sub_issues_completed")
        body = row.get("body")
        if isinstance(total, int) and isinstance(completed, int) and isinstance(body, str):
            # The backlog rows already carry the map's summary and body (config#2587), so the
            # per-map issue read is skipped; a fixture without them still reads the issue below.
            pass
        else:
            try:
                issue = json.loads(run(gh, ["api", "repos/{}/issues/{}".format(row["repo"], row["number"])]))
                summary = issue["sub_issues_summary"]
                total, completed = int(summary["total"]), int(summary["completed"])
                body = str(issue.get("body") or "")
            except (StepError, ValueError, KeyError, TypeError) as exc:
                errors.append("map_close: could not read the sub-issues of {}: {}".format(ref, exc))
                continue
        if total >= 1 and completed == total:
            try:
                unlinked = open_unlinked_refs(body, row, gh)
            except StepError as exc:
                errors.append("map_close: {} held back, could not check its body for open issues: {}".format(ref, exc))
                held.append({"ref": ref, "open": []})
                continue
            if unlinked:
                held.append({"ref": ref, "open": unlinked})
            elif len(candidates) < MAP_CAP:
                candidates.append({"ref": ref, "title": str(row.get("title", ""))[:TITLE_CAP],
                                   "children": total, "url": row.get("url", "")})
            else:
                skipped += 1
    return {"candidates": candidates, "held": held, "truncated": skipped}


def map_close_inputs(rows):
    """The map_close result's inputs (config#2587): every map row's title, url, body and sub-issue counts,
    plus whether each issue its body names is open (from the rows), so an unchanged backlog reuses the part."""
    maps = []
    mentioned = set()
    for row in rows:
        if "wayfinder:map" not in (row.get("labels") or []):
            continue
        body = row.get("body")
        maps.append({"repo": row["repo"], "number": row["number"], "title": row.get("title", ""),
                     "url": row.get("url", ""), "body": body if isinstance(body, str) else None,
                     "total": row.get("sub_issues_total"), "completed": row.get("sub_issues_completed")})
        if isinstance(body, str):
            for repo, number in body_issue_refs(body, row["repo"]):
                mentioned.add((repo.lower(), number))
    open_refs = {(row["repo"].lower(), int(row["number"])) for row in rows}
    return {"maps": maps, "mentioned_open": sorted([list(ref) + [ref in open_refs] for ref in mentioned])}


def cached_map_close(state_dir, rows, gh, errors, write_state):
    """map_close with its unchanged-input cache in DIR/map-close.cache.json, keyed on map_close_inputs
    (config#2587). A pass that adds errors is not cached; --no-state neither reads nor writes it."""
    if not write_state:
        return map_close(rows, gh, errors)
    key = hashlib.sha256(json.dumps(map_close_inputs(rows), sort_keys=True, default=str).encode()).hexdigest()
    path = state_dir / "map-close.cache.json"
    cached = read_json_file(path)
    if cached.get("key") == key and isinstance(cached.get("result"), dict):
        return cached["result"]
    before = len(errors)
    result = map_close(rows, gh, errors)
    if len(errors) == before:
        try:
            state_dir.mkdir(parents=True, exist_ok=True)
            write_private(path, json.dumps({"key": key, "result": result}, separators=(",", ":")) + "\n")
        except OSError:
            pass
    return result


def read_json_file(path):
    """The JSON object in `path`, or {} when it is missing or unreadable (a cache or seen file)."""
    try:
        value = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def health_check(command, repo, since):
    """One trunk-health.sh run as a work order entry; exit 2, no HEALTH line or a crash is verdict none."""
    def entry(verdict, line, **extra):
        return dict({"repo": repo, "verdict": verdict, "since": iso(since), "line": line[:LINE_CAP]}, **extra)

    try:
        done = subprocess.run(shlex.split(command) + [repo, iso(since)], capture_output=True, text=True,
                              check=False, timeout=HEALTH_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return entry("none", str(exc))
    out = done.stdout.strip()
    last = out.splitlines()[-1].strip() if out else ""
    if done.returncode == 0 and last == "HEALTH: ok":
        return entry("ok", last)
    if done.returncode == 1 and last.startswith("HEALTH: fail"):
        return entry("fail", last, criterion=last[len("HEALTH: fail"):].strip()[:LINE_CAP], report=out[-REPORT_CAP:])
    if done.returncode == 3 and last.startswith("HEALTH: soft"):
        return entry("soft", last, criterion=last[len("HEALTH: soft"):].strip()[:LINE_CAP], report=out[-REPORT_CAP:])
    stderr = done.stderr.strip().splitlines()
    why = stderr[-1] if stderr else (last or "no output")
    return entry("none", why if done.returncode == 2 else "exit {}: {}".format(done.returncode, why))


def active_repos(gh, now):
    """The non-archived, non-fork repos of the owner and of each org pushed within the health window, sorted.
    StepError on a gh failure."""
    try:
        active = set()
        for owner in [OWNER] + [org for org in ORGS if org != OWNER]:
            rows = json.loads(run(gh, ["repo", "list", owner, "--no-archived", "--source", "--limit", "200",
                                       "--json", "nameWithOwner,pushedAt"]))
            active |= {row["nameWithOwner"] for row in rows
                       if parse_time(row["pushedAt"]) >= now - HEALTH_WINDOW}
        return sorted(active)
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the repo list was not readable: {}".format(exc))


PAUSE_ISSUE_REPO = os.environ.get("TICK_PREP_PAUSE_REPO") or require_setting("AGENT_LOOP_CONFIG_REPO_OLD")
PAUSE_ISSUE_LIMIT = 100


def repo_forms(repo):
    """`owner/name` written with every owner a repo may have moved between (OWNER and ORGS)."""
    name = repo.partition("/")[2]
    return [owner + "/" + name for owner in [OWNER] + [org for org in ORGS if org != OWNER]]


def pause_issue_matches(issue, repo, criterion):
    """True when the issue is the pause of `repo` for `criterion`: it says trunk-health, names the repo
    (under any owner it has had) and names the criterion, in any wording (the three issues of one pause
    had three titles, example_conf#1722). The `trunk-health-pause: <repo> <criterion>` line the tick
    writes into the issue satisfies all three."""
    text = "{}\n{}".format(issue.get("title") or "", issue.get("body") or "").lower()
    key = (criterion.split() or [""])[0].lower().replace("-", " ")
    spaced = text.replace("-", " ")
    if not key or key not in spaced:
        return False
    for form in repo_forms(repo):
        mention = re.compile(re.escape(form.lower()) + r"(?![\w./-])")
        if mention.search(text) and "trunk health" in spaced:
            return True
    return False


def pause_issues(gh, failing, errors):
    """{repo: {number, url}} for the failing repos that already have an open pause issue: one
    `gh issue list` of the open needs:owner issues, the lowest number of any duplicates. A lookup
    that fails adds one `errors` line and finds nothing."""
    if not failing:
        return {}
    try:
        rows = json.loads(run(gh, ["issue", "list", "-R", PAUSE_ISSUE_REPO, "--state", "open", "--label", "needs:owner",
                                   "--limit", str(PAUSE_ISSUE_LIMIT), "--json", "number,url,title,body,author"]))
        trusted = trusted_logins()
        found = {}
        # Anyone can open an issue with a matching title, so only a trusted author's counts as the pause.
        for issue in sorted((r for r in rows if isinstance(r, dict) and isinstance(r.get("number"), int)
                             and authored_by(r, trusted)),
                            key=lambda r: r["number"]):
            for item in failing:
                if item["repo"] not in found and pause_issue_matches(issue, item["repo"], item.get("criterion", "")):
                    found[item["repo"]] = {"number": issue["number"], "url": issue.get("url")}
        return found
    except (StepError, ValueError, TypeError) as exc:
        errors.append("trunk_health: pause issue lookup: {}".format(exc))
        return {}


def trunk_health(directives_file, state_dir, now, write_state, errors, gh="gh"):
    """The trunk_health entries, one per active repo (every repo is branch + PR): the health of `main`
    after merges, each from 14 days ago. The directives file must be readable, as the other steps
    read it, but its repo lists are not."""
    health = os.environ.get("TICK_PREP_TRUNK_HEALTH") or shlex.quote(str(HERE.parent / "scripts" / "trunk-health.sh"))
    try:
        directives_effective.load_entry(directives_file)
    except ValueError as exc:
        message = "trunk_health: the directives could not be read: {}".format(exc)
        errors.append(message)
        return {"error": message}
    try:
        repos = active_repos(gh, now)
    except StepError as exc:
        message = "trunk_health: {}".format(exc)
        errors.append(message)
        return {"error": message}

    def check(repo):
        return health_check(health, repo, now - HEALTH_WINDOW)

    with ThreadPoolExecutor(max_workers=HEALTH_PARALLEL) as pool:
        entries = list(pool.map(check, repos))
    seen = read_json_file(state_dir / "trunk-health.seen")
    budget = REPORT_BUDGET
    for item in entries:
        if item["verdict"] == "none":
            errors.append("trunk_health: {}: {}".format(item["repo"], item["line"]))
        elif item["verdict"] in ("fail", "soft"):
            item["new"] = seen.get(item["repo"]) != item["line"]
            if len(item["report"]) > budget:
                del item["report"]
            else:
                budget -= len(item["report"])
    failing = [item for item in entries if item["verdict"] == "fail"]
    existing = pause_issues(gh, failing, errors)
    for item in failing:
        if item["repo"] in existing:
            item["pause_issue"] = existing[item["repo"]]
            item["new"] = False
    return entries


def write_private(path, text):
    """Atomic, mode 600: the work order names issues, never a secret, but is not the world's."""
    target = Path(path)
    temp = target.with_name(target.name + ".tmp")
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(text)
    os.replace(temp, target)


def same_sha(left, right):
    """Two SHAs name one commit when one is a prefix of the other (an older record kept 7 characters)."""
    return min(len(left), len(right)) >= 7 and (left.startswith(right) or right.startswith(left))


def board_token():
    token = (os.environ.get("NOTICE_BOARD_TOKEN") or "").strip()
    if token:
        return token
    path = os.environ.get("NOTICE_BOARD_TOKEN_FILE") or str(Path.home() / ".argus" / "sample_board" / "token")
    try:
        token = Path(path).read_text().strip()
    except OSError:
        token = ""
    if not token:
        raise StepError("there is no sample_board device token (NOTICE_BOARD_TOKEN or {})".format(path))
    return token


def board_base(host):
    """The notice board's (and ops hub's) base URL: NOTICE_BOARD_URL, else the private homelab tailnet name; on
    homelab, where the board listens locally, a host with neither reads the local board (example_conf#1462)."""
    base = os.environ.get("NOTICE_BOARD_URL") or directives_effective.homelab_url()
    if not base and host == "homelab":
        base = os.environ.get("TICK_PREP_LOCAL_BOARD_URL") or LOCAL_BOARD_URL
    base = base.rstrip("/")
    if not base:
        raise StepError("no sample_board URL (NOTICE_BOARD_URL or ARGUS_CONFIG_TAILNET_HOST_HOMELAB)")
    return base


def board_flags(host):
    """The open promotion flags, as the board's GET /promotion-flags lists them."""
    url = board_base(host) + "/promotion-flags"
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + board_token()})
    try:
        with urllib.request.urlopen(request, timeout=BOARD_TIMEOUT_SECONDS) as response:
            body = json.load(response)
    except (OSError, http.client.HTTPException, ValueError) as exc:
        raise StepError("the notice board could not be read: {}".format(exc))
    flags = body.get("flags") if isinstance(body, dict) else None
    if not isinstance(flags, list) or not all(isinstance(f, dict) and isinstance(f.get("repo"), str) and isinstance(f.get("sha"), str) for f in flags):
        raise StepError("the notice board's answer was not a flag list")
    return flags


def previous_flags(path, errors):
    """(flags, promoted) of the last pass, or a baseline ([], []) when flags.last is missing or unreadable."""
    try:
        text = Path(path).read_text()
    except FileNotFoundError:
        return [], []
    except OSError as exc:
        errors.append("flags: flags.last could not be read ({}), taken as a baseline".format(exc))
        return [], []
    try:
        data = json.loads(text)
        flags, promoted = data["flags"], data.get("promoted", [])
        for entry in flags + promoted:
            if not isinstance(entry["repo"], str) or not isinstance(entry["sha"], str):
                raise TypeError("an entry without a repo and sha")
    except (ValueError, KeyError, TypeError, AttributeError):
        errors.append("flags: flags.last was unreadable, taken as a baseline")
        return [], []
    return flags, promoted


def deploy_reached(gh, repo, sha, heads=None):
    """The SHA `repo`'s deploy is at when it is at or past `sha` (compare says identical or ahead), else None.
    Ahead means a newer flag replaced `sha` and the owner approved that one (example_conf#1441). `heads` caches
    each repo's deploy head for one pass, so several flags on a repo read it once. Raises StepError."""
    try:
        if heads is not None and repo in heads:
            deploy = heads[repo]
        else:
            deploy = json.loads(run(gh, ["api", "repos/{}/branches/deploy".format(repo)]))["commit"]["sha"]
            if heads is not None:
                heads[repo] = deploy
    except StepError:
        if deploy_branch_missing(repo, gh):
            return None
        raise
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the answer was not readable: {}".format(exc))
    try:
        status = json.loads(run(gh, ["api", "repos/{}/compare/{}...{}".format(repo, sha, deploy)]))["status"]
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the answer was not readable: {}".format(exc))
    return deploy if status in ("identical", "ahead") else None


def issue_refs(entry):
    """(owner/name, number, from_note) for the issue a flag names and the ones its note names."""
    seen, refs = set(), []
    for text, from_note in ((entry.get("issue"), False), (entry.get("note"), True)):
        for match in ISSUE_REF.finditer(text if isinstance(text, str) else ""):
            key = ("{}/{}".format(match.group("owner") or OWNER, match.group("name")), int(match.group("number")))
            if key not in seen:
                seen.add(key)
                refs.append(key + (from_note,))
    return refs


def decision_lines(promoted, gh, errors):
    """(lines, keys): a line for each promoted flag whose issue (or one its note names) is open with needs:owner,
    and the `<repo> <sha>` key of each flag that has one (the identity promoted_followup wakes once per)."""
    verdicts, lines, keys = {}, [], []
    for entry in sorted(promoted, key=lambda p: str(p.get("seen_at", "")), reverse=True):
        for repo, number, from_note in issue_refs(entry):
            if (repo, number) not in verdicts:
                if len(verdicts) >= QUEUE_REF_CAP:
                    continue
                try:
                    issue = json.loads(run(gh, ["issue", "view", str(number), "-R", repo, "--json", "state,labels"]))
                    verdicts[(repo, number)] = issue["state"] == "OPEN" and any(
                        label.get("name") == "needs:owner" for label in issue["labels"])
                except (StepError, ValueError, KeyError, TypeError, AttributeError) as exc:
                    verdicts[(repo, number)] = False
                    if not from_note:
                        errors.append("flags: could not read {}#{} for a promoted flag: {}".format(repo, number, exc))
            if verdicts[(repo, number)]:
                lines.append("{} {} promoted; {}/{} can go ahead".format(
                    entry["repo"].split("/")[-1], entry["sha"][:7], repo.split("/")[-1], number))
                key = "{} {}".format(entry["repo"], entry["sha"])
                if key not in keys:
                    keys.append(key)
    return lines, keys


CARD_KINDS = ("new", "replacement", "standing")
FAILING_CONCLUSIONS = ("failure", "timed_out", "cancelled", "action_required", "startup_failure")


def failing_checks(gh, repo, sha):
    """Names of the checks whose latest run on `sha` is completed and failed. A re-run that passed is not failing
    (config#2010). Raises StepError."""
    try:
        runs = json.loads(run(gh, ["api", "repos/{}/commits/{}/check-runs?per_page=100".format(repo, sha)]))["check_runs"]
        latest = {}
        for check in runs:
            if check["name"] not in latest or check["id"] > latest[check["name"]]["id"]:
                latest[check["name"]] = check
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the check runs were not readable: {}".format(exc))
    return sorted(name for name, check in latest.items()
                  if check.get("status") == "completed" and check.get("conclusion") in FAILING_CONCLUSIONS)


def write_blocked(state_dir, opened, checks):
    """flags-blocked.json: each open flag whose checks are red, for the tick-report guard (config#2010)."""
    entries = [{"repo": flag["repo"], "sha": flag["sha"], "short_sha": flag["sha"][:7], "issue": flag.get("issue"),
                "checks": names} for flag, names in zip(opened, checks) if names]
    state_dir.mkdir(parents=True, exist_ok=True)
    write_private(state_dir / "flags-blocked.json", json.dumps(entries, indent=1) + "\n")


def push_cards(state_dir, now, directives_file, cards, errors):
    """Run the promotion-card push helper with the pass's open flags (config#2584)."""
    command = os.environ.get("TICK_PREP_CARD_PUSH") or "python3 {}".format(shlex.quote(str(HERE / "tick-card-push.py")))
    argv = shlex.split(command) + ["--state-dir", str(state_dir), "--now", iso(now)]
    if directives_file:
        argv += ["--directives", str(directives_file)]
    try:
        result = subprocess.run(argv, input=json.dumps(cards), capture_output=True, text=True,
                                timeout=STEP_TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        errors.append("cards: card push failed: {}".format(error))
        return
    if result.returncode != 0:
        detail = (result.stderr or "").strip().splitlines()
        errors.append("cards: card push failed: {}".format(detail[-1] if detail else "exit {}".format(result.returncode)))


def flag_watch(state_dir, now, gh, write_state, errors, host):
    baseline = not (state_dir / "flags.last").exists()
    previous, kept_promoted = previous_flags(state_dir / "flags.last", errors)
    try:
        board = board_flags(host)
    except StepError as exc:
        message = "flags: {}".format(exc)
        errors.append(message)
        if write_state:
            write_blocked(state_dir, [], [])
        return {"error": message}
    heads = {}
    promoted = [p for p in kept_promoted if now - parse_time(str(p.get("seen_at") or "")) <= PROMOTED_KEEP] \
        if all(isinstance(p.get("seen_at"), str) for p in kept_promoted) else []

    def record_promoted(flag, reached):
        if not any(p["repo"] == flag["repo"] and same_sha(p["sha"], reached) for p in promoted):
            promoted.append({"repo": flag["repo"], "sha": reached, "seen_at": iso(now),
                             "issue": flag.get("issue"), "note": flag.get("note") or ""})

    # The board can still list a flag after the owner promoted it ("Approve flagged" promotes every card in
    # one tap), so an open flag is read against its repo's live `deploy` before anything names it
    # (example_conf#1713). One `deploy` read per repo per pass; a flag deploy cannot be read for stays open.
    opened, cards, unverified = [], [], set()
    for entry in board:
        flag = {"repo": entry["repo"], "sha": entry["sha"], "raised_at": entry.get("raisedAt") or "",
                "issue": entry.get("issue"), "note": entry.get("note") or ""}
        if isinstance(entry.get("queue"), dict):
            flag["queue"] = entry["queue"]
        try:
            reached = deploy_reached(gh, flag["repo"], flag["sha"], heads)
        except StepError as exc:
            errors.append("flags: could not tell whether deploy reached {} {}: {}".format(flag["repo"], flag["sha"][:7], exc))
            unverified.add(len(opened))
            reached = None
        if reached:
            record_promoted(flag, reached)
            continue
        opened.append(flag)
        cards.append(str(entry.get("card") or ""))
    # What kind of card each open flag is (config#2474): `new` when the repo had no flag at the last pass (a
    # withdrawn card is dropped from flags.last, so a flag raised after one is new), `replacement` when it took the
    # place of a different SHA on a standing card, else the kind already recorded for that SHA. A missing
    # flags.last is a baseline: every card is `standing`, so a fresh state dir does not report them all.
    for flag in opened:
        same = next((p for p in previous if p["repo"] == flag["repo"] and same_sha(p["sha"], flag["sha"])), None)
        if same is not None:
            flag["card_kind"] = same.get("card_kind") if same.get("card_kind") in CARD_KINDS else "standing"
        elif not baseline and any(p["repo"] == flag["repo"] for p in previous):
            flag["card_kind"] = "replacement"
        else:
            flag["card_kind"] = "standing" if baseline else "new"
    flags = list(opened)
    for flag in previous:
        if any(f["repo"] == flag["repo"] and same_sha(f["sha"], flag["sha"]) for f in flags):
            continue
        try:
            reached = deploy_reached(gh, flag["repo"], flag["sha"], heads)
        except StepError as exc:
            errors.append("flags: could not tell whether deploy reached {} {}: {}".format(flag["repo"], flag["sha"][:7], exc))
            flags.append(flag)
            continue
        if reached:
            record_promoted(flag, reached)
    checks = []
    for flag in opened:
        try:
            checks.append(failing_checks(gh, flag["repo"], flag["sha"]))
        except StepError as exc:
            errors.append("flags: could not read the checks on {} {}: {}".format(flag["repo"], flag["sha"][:7], exc))
            checks.append([])
    if write_state:
        state_dir.mkdir(parents=True, exist_ok=True)
        write_private(state_dir / "flags.last", json.dumps({"read_at": iso(now), "flags": flags, "promoted": promoted}, indent=1) + "\n")
        write_blocked(state_dir, opened, checks)
    newest = sorted(promoted, key=lambda p: p["seen_at"], reverse=True)[:PROMOTED_SHOWN]
    lines, keys = decision_lines(promoted, gh, errors)
    queued = []
    for flag in opened:
        queue = flag.get("queue")
        if not isinstance(queue, dict) or queue.get("state") != "queued":
            continue
        target, approved = queue.get("targetSha"), queue.get("approvedAt")
        if not isinstance(target, str) or not same_sha(target, flag["sha"]) or not isinstance(approved, str):
            continue
        behind = queue.get("behind")
        blocker = None
        if isinstance(behind, dict) and isinstance(behind.get("repo"), str):
            blocker = {"repo": behind["repo"], "short_sha": str(behind.get("shortSha") or ""),
                       "reason": str(behind.get("reason") or "")}
        queued.append({"repo": flag["repo"], "sha": flag["sha"], "short_sha": flag["sha"][:7],
                       "approved_at": approved, "behind": blocker, "waiting_since": approved})
    return {
        "open": [dict({"repo": f["repo"], "sha": f["sha"], "short_sha": f["sha"][:7], "raised_at": f["raised_at"],
                       "issue": f["issue"], "note": f["note"][:NOTE_CAP], "card": card, "blocked_checks": checks[index],
                       "card_kind": f["card_kind"]},
                      **({"unverified": True} if index in unverified else {}))
                 for index, (f, card) in enumerate(zip(opened, cards))],
        "queued": queued,
        "promoted": [{"repo": p["repo"], "sha": p["sha"], "short_sha": p["sha"][:7], "seen_at": p["seen_at"],
                      "issue": p.get("issue"), "note": str(p.get("note") or "")[:NOTE_CAP]} for p in newest],
        "decision_queue_lines": lines,
        "decision_queue_keys": keys,
    }


def settings_ssh_target(host, env):
    """The ssh target that reads `env`'s live file from this host, or None for an environment it reads itself
    (its own, and windows from WSL2 over /mnt/c)."""
    if env == host or (env == "windows" and host == "wsl2"):
        return None
    if env == "homelab":
        return os.environ.get("TICK_PREP_SSH_HOMELAB") or "homelab"
    return os.environ.get("TICK_PREP_SSH_WSL2") or "wsl"


def settings_check_command(host, env):
    """The argv that reaches `sync-settings.sh <env> --check` from this host: run directly for an environment whose
    live file it can read itself, else through ssh to the host that can."""
    target = settings_ssh_target(host, env)
    if target is None:
        local = os.environ.get("TICK_PREP_SYNC_SETTINGS") or "bash {}".format(shlex.quote(str(HERE.parent / "scripts" / "sync-settings.sh")))
        return shlex.split(local) + [env, "--check", "--only"]
    ssh = os.environ.get("TICK_PREP_SSH") or "ssh"
    remote = "bash {} {} --check --only".format(SETTINGS_REMOTE_SCRIPT, env)
    return shlex.split(ssh) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", target, remote]


def slotted_refs(slots_command):
    """The folded refs of every issue holding a loop-state slot, in any state. Raises StepError."""
    try:
        slots = json.loads(run(slots_command, ["--slots", "all"]))["slots"]
        if not isinstance(slots, list):
            raise TypeError("slots is not a list")
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the slot list was not readable: {}".format(exc))
    return {fold_owner(slot["issue"]) for slot in slots
            if isinstance(slot, dict) and isinstance(slot.get("issue"), str)}


def fold_owner(ref):
    """`ref` (owner/repo#N) with an owner in OWNER or ORGS written as OWNER, so a slot recorded before a
    repo moved to an org still matches the issue (example_conf#1479). A renamed repo folds to its new
    name the same way (RENAMED_REPOS, example_conf#1405)."""
    owner, slash, rest = ref.partition("/")
    if not slash or (owner != OWNER and owner not in ORGS):
        return ref
    repo, mark, number = rest.partition("#")
    return OWNER + slash + RENAMED_REPOS.get(repo, repo) + mark + number


def ghost_assignments(rows, slots_command, gh, now, write_state, errors):
    """The ghost_assignments step: {unassigned, found, remaining[, dry_run][, error]}. See the module docstring."""
    if rows is None:
        return {"error": "the backlog rows are unknown (the backlog rows error says why)"}
    try:
        held = slotted_refs(slots_command)
    except StepError as exc:
        errors.append("ghost_assignments: {}".format(exc))
        return {"error": errors[-1]}
    ghosts = []
    for row in rows:
        try:
            ref = ref_of(row)
            idle = now - parse_time(row["updated_at"])
        except (KeyError, ValueError, TypeError):
            continue
        if row.get("mode") == "AFK" and OWNER in (row.get("assignees") or []) and idle > GHOST_GAP \
                and fold_owner(ref) not in held:
            ghosts.append((row["repo"], row["number"], ref))
    result = {"unassigned": [], "found": len(ghosts), "remaining": max(0, len(ghosts) - GHOST_CAP)}
    if not write_state:
        result["dry_run"] = True
        return result
    pace = float(os.environ.get("TICK_PREP_GHOST_PACE", "1"))
    with tempfile.TemporaryDirectory() as work:
        body = Path(work) / "comment.md"
        body.write_text(GHOST_COMMENT)
        for index, (repo, number, ref) in enumerate(ghosts[:GHOST_CAP]):
            if index:
                time.sleep(pace)
            try:
                run(gh, ["issue", "edit", str(number), "-R", repo, "--remove-assignee", OWNER])
            except StepError as exc:
                errors.append("ghost_assignments {}: {}".format(ref, exc))
                continue
            result["unassigned"].append(ref)
            try:
                run(gh, ["issue", "comment", str(number), "-R", repo, "--body-file", str(body)])
            except StepError as exc:
                errors.append("ghost_assignments {}: unassigned, but the comment failed: {}".format(ref, exc))
    return result


def settings_drift_entry(host, env):
    """One environment's {env, verdict ok|drift|skipped|error, keys, line}. Read-only: only `--check` ever runs.
    A host ssh cannot reach is `skipped` (reason `unreachable`; settings_drift raises it to `error` once it has been
    down for SETTINGS_UNREACHABLE_AFTER). A check that times out or a live file the script cannot compare is `error`."""
    def entry(verdict, line, keys=()):
        result = {"env": env, "verdict": verdict, "keys": list(keys), "line": line}
        if verdict == "error":
            result["error"] = line
        return result

    argv = settings_check_command(host, env)
    remote = settings_ssh_target(host, env) is not None
    try:
        timeout = float(os.environ.get("TICK_PREP_SETTINGS_DRIFT_TIMEOUT") or SETTINGS_DRIFT_TIMEOUT_SECONDS)
        done = subprocess.run(argv, capture_output=True, text=True, check=False, timeout=timeout)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        return entry("error", "{}: {}".format(os.path.basename(argv[0]), exc))
    if done.returncode == 0:
        return entry("ok", "in sync")
    output = done.stdout.splitlines()
    if done.returncode == 1 and any(l.startswith("DRIFT:") for l in output):
        if any(l.startswith("DRIFT: live settings absent") for l in output):
            detail, keys = "live file absent", []
        else:
            listed = next((l.split(": ", 1)[1] for l in output if l.startswith("  keys changing in live: ")), "")
            keys = [] if not listed or listed.startswith("(none") else listed.split(", ")
            detail = ", ".join(keys) if keys else "formatting only"
        line = "Settings drift: {env} ({detail}). Owner step, run on {where}: bash {script} {env}".format(
            env=env, detail=detail, where=SETTINGS_OWNER_HOST[env], script=SETTINGS_REMOTE_SCRIPT)
        return entry("drift", line, keys)
    lines = [l.strip() for l in done.stderr.splitlines() + output if l.strip()]
    reason = next((l[len("ERROR: "):] for l in lines if l.startswith("ERROR: ")), lines[-1] if lines else "no message")
    if remote and done.returncode == SSH_FAILED:
        result = entry("skipped", "skipped: unreachable ({})".format(reason)[:LINE_CAP])
        result["reason"] = "unreachable"
        return result
    return entry("error", "{} exited {}: {}".format(os.path.basename(argv[0]), done.returncode, reason)[:LINE_CAP])


def settings_target_entries(host, envs):
    """The entries for the environments behind one ssh target, in order. The first unreachable answer stands for
    the rest: the host is probed once, not once per environment (example_conf#1528)."""
    entries = []
    for env in envs:
        if entries and entries[0].get("reason") == "unreachable":
            entries.append(dict(entries[0], env=env))
        else:
            entries.append(settings_drift_entry(host, env))
    return entries


def settings_drift(host, errors, state_dir, now, write_state):
    """The settings_drift entries for the environments this host can reach, in SETTINGS_DRIFT_ENVS order.
    A host that does not answer ssh is `skipped: unreachable`, with no `errors` line, until DIR/settings-drift.json
    says the first poll that found it down was over SETTINGS_UNREACHABLE_AFTER ago; a poll that reaches it clears
    the record (example_conf#1528)."""
    envs = SETTINGS_DRIFT_ENVS[host]
    groups = {}
    for env in envs:
        target = settings_ssh_target(host, env)
        groups.setdefault(target if target is not None else ("local", env), []).append(env)
    with ThreadPoolExecutor(max_workers=len(groups)) as pool:
        done = list(pool.map(lambda members: settings_target_entries(host, members), groups.values()))
    by_env = {e["env"]: e for members in done for e in members}
    path = state_dir / "settings-drift.json"
    down = {k: v for k, v in read_json_file(path).items() if isinstance(k, str) and isinstance(v, str)}
    before = dict(down)
    for target, members in zip(groups, done):
        if isinstance(target, tuple):
            continue
        if members[0].get("reason") != "unreachable":
            down.pop(target, None)
            continue
        try:
            since = parse_time(down[target])
        except (KeyError, ValueError):
            since = now
        down[target] = iso(since)
        if now - since > SETTINGS_UNREACHABLE_AFTER:
            hours = int((now - since).total_seconds() // 3600)
            for e in members:
                e["verdict"] = "error"
                e["line"] = "unreachable for {} hours: {}".format(hours, e["line"])[:LINE_CAP]
                e["error"] = e["line"]
                e.pop("reason", None)
    if write_state and down != before:
        state_dir.mkdir(parents=True, exist_ok=True)
        write_private(path, json.dumps(down, indent=1) + "\n")
    entries = [by_env[env] for env in envs]
    for e in entries:
        if e["verdict"] == "error":
            errors.append("settings drift: {}: {}".format(e["env"], e["line"]))
    return entries


def default_t3():
    found = shutil.which("t3")
    if found:
        return shlex.quote(found)
    home = Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3")
    try:
        active = json.loads((home / "runtime" / "service-state.json").read_text())["activeVersion"]
    except (OSError, ValueError, KeyError):
        raise StepError("t3 is not on PATH and the active version could not be read from {}".format(home))
    return shlex.quote(str(home / "runtime" / "versions" / active / "t3"))


def uptime_seconds():
    """Seconds since this host booted, or None when it cannot be read (then it reads as long after boot)."""
    try:
        return float(Path(os.environ.get("TICK_PREP_UPTIME_FILE") or "/proc/uptime").read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None


def read_link(command):
    """The homelab entry of `t3 environment list --json`, or None when it is not listed. StepError or ValueError on a bad read."""
    listing = json.loads(run(command, ["environment", "list", "--json"]))
    if not isinstance(listing, list):
        raise ValueError("not a list")
    return next((e for e in listing if isinstance(e, dict) and e.get("label") == LINK_LABEL), None)


def link_expired(entry, now):
    """The entry's expiry and whether it has passed. KeyError, ValueError, TypeError or AttributeError when unreadable."""
    expires = parse_time(entry["expiresAt"])
    return expires, expires <= now


def t3_link(command, now, errors):
    """The homelab link: listed, and not expired. A t3 that fails is an error, never an expired link.

    Right after a boot the tailnet and the T3 server come up late (example_conf#1641), so a read that fails or
    finds the link unreachable inside LINK_BOOT_WINDOW_SECONDS of boot is repeated for up to
    LINK_RETRY_SECONDS. One still failing is reported as before, marked transient after boot."""
    command = command or default_t3()
    uptime = uptime_seconds()
    booting = uptime is not None and uptime < LINK_BOOT_WINDOW_SECONDS
    deadline = time.monotonic() + (LINK_RETRY_SECONDS if booting else 0)
    after_boot = " (transient after boot: WSL2 up {} min, clears when the link answers)".format(int((uptime or 0) // 60))
    while True:
        try:
            entry = read_link(command)
            problem = None
        except (StepError, ValueError) as exc:
            entry = None
            problem = ("t3 link: {}".format(exc) if isinstance(exc, StepError)
                       else "t3 link: `t3 environment list --json` was not JSON: {}".format(exc))
        if problem is None and entry is not None:
            try:
                expires, expired = link_expired(entry, now)
            except (KeyError, ValueError, TypeError, AttributeError):
                message = "t3 link: the {} link has no readable expiresAt".format(LINK_LABEL)
                errors.append(message)
                return {"error": message}
            if expired or entry.get("status") == "reachable":
                break
        elif problem is None:
            break
        if not (booting and time.monotonic() < deadline):
            break
        time.sleep(LINK_RETRY_EVERY_SECONDS)
    if problem is not None:
        message = problem + (after_boot if booting else "")
        errors.append(message)
        return {"error": message}
    if entry is None:
        return {"ok": False, "expires_at": None, "reachable": False, "problem": "missing"}
    reachable = entry.get("status") == "reachable"
    transient = booting and not reachable and not expired
    if not reachable and not expired:
        errors.append("t3 link: {} is not reachable: {}{}".format(
            LINK_LABEL, entry.get("lastError") or entry.get("status"), after_boot if transient else ""))
    result = {"ok": not expired, "expires_at": iso(expires), "reachable": reachable}
    if transient:
        result["transient_after_boot"] = True
    if expired:
        result["problem"] = "expired"
    return result


def t3_stale(command, state_dir, host, now, write_state, errors):
    """The staleness line, if any, goes to `errors`. A check that fails is an error line, never a reason."""
    args = ["--state-dir", str(state_dir), "--host", host, "--now", iso(now)] + ([] if write_state else ["--no-state"])
    try:
        result = json.loads(run(command, args))
        if not isinstance(result, dict):
            raise ValueError("not an object")
    except StepError as exc:
        message = "t3 stale: {}".format(exc)
    except ValueError as exc:
        message = "t3 stale: the check did not print JSON: {}".format(exc)
    else:
        if isinstance(result.get("line"), str) and result["line"]:
            errors.append(result["line"])
        elif isinstance(result.get("error"), str):
            errors.append(result["error"])
        return result
    errors.append(message)
    return {"host": host, "error": message}


def split_ci_ref(ci_ref, repo):
    """(repo, sha, explicit) for a trunk ci_ref. `owner/repo@sha` names the repo the push was in (a multi-repo slot
    whose last push is outside the issue's repo, example_conf#1438); a bare SHA is read in `repo`, the
    issue's. Raises StepError on an `@` ref that is not owner/repo@sha."""
    if "@" not in ci_ref:
        return repo, ci_ref, False
    target, _, sha = ci_ref.partition("@")
    if not CROSS_REPO_TARGET.match(target) or not sha:
        raise StepError("the ci_ref {!r} is not owner/repo@sha".format(ci_ref))
    return target, sha, True


def full_sha(sha, repo, gh):
    """`sha` as the 40-hex SHA `gh run list --commit` filters on: it matches the full head_sha only, so a short
    SHA lists no run (example_conf#1531). A short one is expanded through the commits API in `repo`; one that
    does not expand is a StepError that says so, not the another-repo hint. A full or non-hex ref is unchanged."""
    if not SHORT_SHA.match(sha):
        return sha
    try:
        full = run(gh, ["api", "repos/{}/commits/{}".format(repo, sha), "--jq", ".sha"]).strip()
    except StepError as exc:
        raise StepError("short SHA {} did not expand in {} ({}): the slot's ref must be the full SHA "
                        "(git rev-parse HEAD)".format(sha, repo, exc))
    if not re.fullmatch(r"[0-9a-f]{40}", full):
        raise StepError("short SHA {} did not expand to a full SHA in {}: the slot's ref must be the full SHA "
                        "(git rev-parse HEAD)".format(sha, repo))
    return full


PR_PASSED_CONCLUSIONS = ("SUCCESS", "SKIPPED", "NEUTRAL")


def rollup_outcome(nodes):
    """('pending'|'green'|'red', failing) from a PR's statusCheckRollup entries (CheckRun or StatusContext).

    Every entry is judged (config#2187: `gh pr checks` can hide a failed run behind a later pass), except a
    CANCELLED run that a same-named run on the same head has superseded (config#2206): a cancel is not a
    failure, so only failures block. Raises TypeError when an entry is not an object."""
    checks = [check for check in nodes if check is not None]
    for check in checks:
        if not isinstance(check, dict):
            raise TypeError("check entry was not an object")
    names_with_other_runs = {
        check.get("name") for check in checks
        if check.get("__typename") == "CheckRun" and str(check.get("conclusion") or "").upper() != "CANCELLED"
    }
    rows, pending, failing = 0, False, []
    for check in checks:
        if (check.get("__typename") == "CheckRun" and str(check.get("conclusion") or "").upper() == "CANCELLED"
                and check.get("name") in names_with_other_runs):
            continue
        rows += 1
        is_status = (
            check.get("__typename") == "StatusContext"
            or (check.get("__typename") != "CheckRun" and "state" in check
                and "status" not in check and "conclusion" not in check)
        )
        if is_status:
            name_ = check.get("context") or ""
            state_ = str(check.get("state") or "").upper()
            link_ = check.get("targetUrl") or ""
            if state_ in ("EXPECTED", "PENDING"):
                pending = True
            elif state_ != "SUCCESS":
                failing.append({"name": name_, "url": link_})
        else:
            name_ = check.get("name") or ""
            status_ = str(check.get("status") or "").upper()
            conclusion_ = str(check.get("conclusion") or "").upper()
            if status_ != "COMPLETED":
                pending = True
            elif conclusion_ not in PR_PASSED_CONCLUSIONS:
                failing.append({"name": name_, "url": check.get("detailsUrl") or ""})
    if not rows or pending:
        return "pending", []
    return ("red" if failing else "green"), failing


def check_outcome(ci_ref, repo, gh, bare_empty_is_error=False):
    """('pending'|'green'|'red', failing) for one ci_ref. A PR URL reads its `statusCheckRollup` via
    `gh pr view`, `owner/repo@sha` a trunk SHA's push runs in that repo, anything else a trunk SHA whose push
    runs are listed in `repo`. No check or run yet is pending: CI has not started. With `bare_empty_is_error`,
    a bare SHA that lists no run at all is an error instead: it may be a SHA from another repo, which would
    wait forever (example_conf#1438). Raises StepError."""
    try:
        if ci_ref.startswith(("http://", "https://")):
            view = json.loads(run(gh, ["pr", "view", ci_ref, "--json", "statusCheckRollup"]))
            if not isinstance(view, dict):
                raise TypeError("PR view was not an object")
            rollup = view["statusCheckRollup"]
            if rollup is None:
                rollup = []
            if not isinstance(rollup, list):
                raise TypeError("statusCheckRollup was not a list")
            return rollup_outcome(rollup)
        else:
            run_repo, sha, explicit = split_ci_ref(ci_ref, repo)
            sha = full_sha(sha, run_repo, gh)
            runs = json.loads(run(gh, ["run", "list", "--repo", run_repo, "--commit", sha, "--json",
                                       "databaseId,name,status,conclusion,url"]))
            if not runs and bare_empty_is_error and not explicit:
                raise StepError("no run of {} in {}: if the push was in another repo, the slot's ref must be "
                                "owner/repo@sha".format(sha, run_repo))
            rows = [(r["name"], r["status"], r["conclusion"], r.get("url") or "") for r in runs]
            pending = [r for r in rows if r[1] != "completed"]
            failing = [(r[0], r[2], r[3]) for r in rows if r[1] == "completed" and r[2] not in RUN_PASSED]
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the checks were not readable: {}".format(exc))
    if not rows or pending:
        return "pending", []
    return ("red" if failing else "green"), [{"name": f[0], "url": f[-1]} for f in failing]


PR_URL_RE = re.compile(r"^https?://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/(\d+)(?:/.*)?$")
PR_BATCH_QUERY = """query { repository(owner: "%s", name: "%s") { %s } }"""
PR_BATCH_FIELDS = ("p%d: pullRequest(number: %d) { state statusCheckRollup { contexts(first: 100) "
                   "{ pageInfo { hasNextPage } nodes { __typename "
                   "... on CheckRun { name status conclusion detailsUrl } "
                   "... on StatusContext { context state targetUrl } } } } }")


def batch_pr_reads(pr_slots, gh):
    """{ci_ref: {result, failing, state}} read as one GraphQL query per repo (config#2587), for the
    awaiting_ci slots whose ci_ref is a PR URL. A repo whose query fails or omits a PR, or a PR with
    more than 100 check contexts, is left out so the caller falls back to `gh pr view`.
    A TICK_PREP_GH stub keeps the old per-PR calls unless TICK_PREP_PR_BATCH is set (the test seam)."""
    if os.environ.get("TICK_PREP_GH") and not os.environ.get("TICK_PREP_PR_BATCH"):
        return {}
    by_repo = {}
    for ci_ref in pr_slots:
        match = PR_URL_RE.match(ci_ref)
        if match:
            by_repo.setdefault((match.group(1), match.group(2)), []).append(ci_ref)

    def read_repo(repo, refs):
        owner, name = repo
        numbers = []
        for ci_ref in refs:
            number = int(PR_URL_RE.match(ci_ref).group(3))
            if number not in numbers:
                numbers.append(number)
        fields = " ".join(PR_BATCH_FIELDS % (index, number) for index, number in enumerate(numbers))
        try:
            data = json.loads(run(gh, ["api", "graphql", "-f", "query=" + PR_BATCH_QUERY % (owner, name, fields)], owner=owner))["data"]
            node = data["repository"]
        except (StepError, ValueError, KeyError, TypeError):
            return {}
        found = {}
        for ci_ref in refs:
            number = int(PR_URL_RE.match(ci_ref).group(3))
            index = numbers.index(number)
            pr = node.get("p%d" % index) if isinstance(node, dict) else None
            if not isinstance(pr, dict):
                continue
            rollup = pr.get("statusCheckRollup")
            contexts = rollup.get("contexts") if isinstance(rollup, dict) else None
            if isinstance(contexts, dict) and ((contexts.get("pageInfo") or {}).get("hasNextPage")):
                continue
            nodes = contexts.get("nodes") if isinstance(contexts, dict) else []
            if nodes is None:
                nodes = []
            if not isinstance(nodes, list):
                continue
            try:
                result, failing = rollup_outcome(nodes)
            except TypeError:
                continue
            found[ci_ref] = {"result": result, "failing": failing[:FAILING_SHOWN],
                             "state": str(pr.get("state") or "OPEN").upper()}
        return found

    batched = {}
    if by_repo:
        with ThreadPoolExecutor(max_workers=min(4, len(by_repo))) as pool:
            for found in pool.map(lambda item: read_repo(item[0], item[1]), by_repo.items()):
                batched.update(found)
    return batched


def slot_hosts(host):
    """The hosts whose awaiting_ci slots this host watches: TICK_PREP_SLOT_HOSTS (comma-separated), else its own.
    The WSL2 lease holder launches homelab slots too (argus/58), so its service sets wsl2,homelab."""
    listed = [h.strip() for h in (os.environ.get("TICK_PREP_SLOT_HOSTS") or "").split(",") if h.strip()]
    return listed or [host]


def awaiting_ci(command, gh, host, seen, errors, trace=None):
    """The awaiting_ci step: {waiting, done[, error]}. See the module docstring.
    A list passed as `trace` collects one line per slot read (example_conf#1613); the result is unchanged."""
    def note(line):
        if trace is not None:
            trace.append(line)

    try:
        listing = json.loads(run(command, ["--slots", "awaiting_ci"]))
        slots = listing["slots"]
        if not isinstance(slots, list):
            raise TypeError("slots is not a list")
    except StepError as exc:
        errors.append("awaiting_ci: {}".format(exc))
        return {"error": errors[-1]}
    except (ValueError, KeyError, TypeError) as exc:
        errors.append("awaiting_ci: the slot list was not readable: {}".format(exc))
        return {"error": errors[-1]}
    handed = seen.get("awaiting_ci_done")
    handed = handed if isinstance(handed, list) else []
    hosts = slot_hosts(host)
    note("slot_list returned {} awaiting_ci slot(s)".format(len(slots)))
    pr_refs = [slot["ci_ref"] for slot in slots
               if isinstance(slot, dict) and isinstance(slot.get("issue"), str) and slot.get("host") in hosts
               and isinstance(slot.get("ci_ref"), str) and slot["ci_ref"].startswith(("http://", "https://"))]
    batched = batch_pr_reads(pr_refs, gh)
    if batched:
        note("batched PR checks read for {} PR(s) in one query per repo".format(len(batched)))
    waiting, done, handover = 0, [], []
    for slot in slots:
        label = "{} {} host={}".format(slot.get("issue"), slot.get("ci_ref"), slot.get("host")) \
            if isinstance(slot, dict) else repr(slot)
        if not isinstance(slot, dict) or not isinstance(slot.get("issue"), str):
            note("{}: skipped, not a slot with an issue".format(label))
            continue
        if slot.get("host") not in hosts:
            note("{}: skipped, host not watched ({})".format(label, ",".join(hosts)))
            continue
        if not isinstance(slot.get("ci_ref"), str) or not slot["ci_ref"]:
            note("{}: skipped, no ci_ref".format(label))
            continue
        issue, ci_ref = slot["issue"], slot["ci_ref"]
        repo = issue.rsplit("#", 1)[0]
        batch = batched.get(ci_ref)
        if batch is not None:
            result, failing = batch["result"], batch["failing"]
        else:
            try:
                result, failing = check_outcome(ci_ref, repo, gh, bare_empty_is_error=True)
            except StepError as exc:
                errors.append("awaiting_ci {}: {}".format(issue, exc))
                note("{}: error, counted as waiting".format(label))
                waiting += 1
                continue
        note("{}: {}".format(label, result))
        if result == "pending":
            waiting += 1
            continue
        key = "{} {}".format(issue, ci_ref)
        if slot.get("merge_on_green") is True and result == "green" and ci_ref.startswith(("http://", "https://")):
            if batch is not None:
                state = batch["state"]
            else:
                try:
                    state = json.loads(run(gh, ["pr", "view", ci_ref, "--json", "state"]))["state"]
                except (StepError, ValueError, KeyError, TypeError):
                    state = "OPEN"
            if state == "MERGED":
                done.append({"issue": issue, "thread_id": slot.get("thread_id"), "ci_ref": ci_ref,
                             "result": "merged", "failing": [], "key": key, "new": key not in handed})
            else:
                handover.append({"issue": issue, "thread_id": slot.get("thread_id"), "pr": ci_ref, "key": key,
                                 "host": slot.get("host"), "provider": slot.get("provider"),
                                 "model": slot.get("model")})
            continue
        done.append({"issue": issue, "thread_id": slot.get("thread_id"), "ci_ref": ci_ref, "result": result,
                     "failing": failing[:FAILING_SHOWN], "key": key, "new": key not in handed})
    return {"waiting": waiting, "done": done, "handover": handover}


def t3_state_db():
    override = os.environ.get("TICK_PREP_T3_DB")
    if override:
        return override
    return str(Path(os.environ.get("T3CODE_HOME") or Path.home() / ".t3") / "userdata" / "statev2.sqlite")


def pending_request_count(db_path, thread_id):
    """The runtime requests (tool approvals, user input) still pending on a thread in this host's T3 state."""
    if not Path(db_path).is_file():
        raise StepError("the T3 state {} does not exist".format(db_path))
    try:
        db = sqlite3.connect("file:{}?mode=ro".format(db_path), uri=True, timeout=10)
        try:
            row = db.execute("SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests "
                             "WHERE thread_id = ? AND status = 'pending'", (thread_id,)).fetchone()
        finally:
            db.close()
    except sqlite3.Error as exc:
        raise StepError("the T3 state could not be read: {}".format(exc))
    return row[0]


def thread_failures(local_host, slot_host, thread_ids):
    """{thread_id: {failed, error, failed_at}} for threads held by `slot_host`, read from its T3 state: here for a
    slot on this host, over ssh for the other. StepError when the host cannot be read."""
    target = settings_ssh_target(local_host, slot_host)
    if target is None:
        argv = ["python3", str(HERE / "t3-thread-failed.py"), "--db", t3_state_db()]
        opencode_log = os.environ.get("TICK_PREP_OPENCODE_LOG")
        if opencode_log:
            argv.extend(["--opencode-log", opencode_log])
        opencode_db = os.environ.get("TICK_PREP_OPENCODE_DB")
        if opencode_db:
            argv.extend(["--opencode-db", opencode_db])
        argv.extend(list(thread_ids))
    else:
        ssh = os.environ.get("TICK_PREP_SSH") or "ssh"
        remote = "python3 {} {}".format(THREAD_FAILED_REMOTE_SCRIPT, " ".join(shlex.quote(t) for t in thread_ids))
        argv = shlex.split(ssh) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", target, remote]
    try:
        done = subprocess.run(argv, capture_output=True, text=True, check=False, timeout=THREAD_FAILED_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise StepError("{}: {}".format(os.path.basename(argv[0]), exc))
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        raise StepError("exited {}: {}".format(done.returncode, lines[-1] if lines else "no message"))
    try:
        threads = json.loads(done.stdout)["threads"]
        if not isinstance(threads, dict):
            raise TypeError("threads is not an object")
    except (ValueError, KeyError, TypeError) as exc:
        raise StepError("the thread check did not print a thread list: {}".format(exc))
    return threads


def running_worker_states(command, host, errors, step, states=("running",), all_slots=False):
    """[(slot, state)] for each slot of a watched host whose worker thread its host's T3 state answers for,
    state being that thread's thread_failures entry, kept to the slot `states` (all of them with `all_slots`,
    which reads the slot list once as `--slots all`). None when the slot list cannot be read (the reason goes on
    `errors`, prefixed with `step`). A host that cannot be read puts its error on `errors` and its slots are left
    out, so they are never counted as checked."""
    try:
        listing = json.loads(run(command, ["--slots", "all" if all_slots else states[0]]))
        slots = listing["slots"]
        if not isinstance(slots, list):
            raise TypeError("slots is not a list")
    except StepError as exc:
        errors.append("{}: {}".format(step, exc))
        return None
    except (ValueError, KeyError, TypeError) as exc:
        errors.append("{}: the slot list was not readable: {}".format(step, exc))
        return None
    hosts = slot_hosts(host)
    by_host = {}
    for slot in slots:
        if isinstance(slot, dict) and isinstance(slot.get("issue"), str) and isinstance(slot.get("thread_id"), str) \
                and slot["thread_id"] and slot.get("host") in hosts \
                and (all_slots or slot.get("state", "running") in states):
            by_host.setdefault(slot["host"], []).append(slot)
    pairs = []
    for slot_host, group in by_host.items():
        ids = sorted({s["thread_id"] for s in group})
        try:
            states = thread_failures(host, slot_host, ids)
        except StepError as exc:
            errors.append("{}: {}: {}".format(step, slot_host, exc))
            continue
        pairs.extend((slot, states.get(slot["thread_id"])) for slot in group)
    return pairs


DEFAULT_OPENCODE_RETRY_MS = 3600000
MARK_OUT_TIMEOUT_SECONDS = 15


def default_opencode_retry_ms():
    raw_ms = os.environ.get("TICK_PREP_OPENCODE_RETRY_MS")
    if raw_ms:
        try:
            value = int(raw_ms)
            if value > 0:
                return value
        except ValueError:
            pass
    raw_min = os.environ.get("OPENCODE_LIMIT_HOLD_MINUTES")
    if raw_min:
        try:
            minutes = int(raw_min)
            if minutes > 0:
                return minutes * 60000
        except ValueError:
            pass
    return DEFAULT_OPENCODE_RETRY_MS


def budget_signals_bin():
    override = os.environ.get("TICK_PREP_BUDGET_SIGNALS")
    if override:
        return override
    found = shutil.which("budget-signals")
    if found:
        return found
    for candidate in (Path.home() / ".local" / "bin" / "budget-signals",
                      HERE.parent / "envs" / "wsl2" / "bin" / "budget-signals"):
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def mark_provider_out(provider, refused_at, retry_after_ms, errors):
    """Mark `provider` out of routing in budget-signals until `refused_at` + `retry_after_ms` (config#2163)."""
    binary = budget_signals_bin()
    if not binary:
        errors.append("worker_failed: could not mark {} out: budget-signals not found".format(provider))
        return
    argv = shlex.split(binary) + [
        "--mark-out", provider,
        "--refused-at", refused_at,
        "--retry-after-ms", str(int(retry_after_ms)),
    ]
    try:
        done = subprocess.run(argv, capture_output=True, text=True, check=False, timeout=MARK_OUT_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        errors.append("worker_failed: could not mark {} out: {}".format(provider, exc))
        return
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        errors.append("worker_failed: could not mark {} out: exited {}: {}".format(
            provider, done.returncode, lines[-1] if lines else "no message"))


def worker_failed(command, host, seen, errors, write_state=False, now=None):
    """The worker_failed step: {checked, failed[, error]}. See the module docstring."""
    pairs = running_worker_states(command, host, errors, "worker_failed")
    if pairs is None:
        return {"error": errors[-1]}
    handed = seen.get("worker_failed")
    handed = handed if isinstance(handed, list) else []
    now_dt = now if now is not None else datetime.now(timezone.utc)
    failed = []
    marks = {}
    for slot, state in pairs:
        if not isinstance(state, dict) or state.get("failed") is not True:
            continue
        error = state.get("error") if isinstance(state.get("error"), str) else "no error text recorded"
        key = "{} {} {}".format(slot["issue"], slot["thread_id"], state.get("failed_at"))
        row = {"issue": slot["issue"], "thread_id": slot["thread_id"], "host": slot["host"], "error": error,
               "failed_at": state.get("failed_at"), "key": key, "new": key not in handed}
        # config#2596: a failed turn shorter than 60 s is a launch failure (bad variant,
        # provider rejection) — the tick frees the slot and relaunches on another provider,
        # not resume the same dead model.
        if state.get("short_run") is True:
            row["short_run"] = True
        if isinstance(state.get("run_seconds"), int):
            row["run_seconds"] = state["run_seconds"]
        refusal = state.get("provider_refusal")
        if isinstance(refusal, dict) and isinstance(refusal.get("provider"), str) and refusal["provider"]:
            provider = refusal["provider"]
            row["provider"] = provider
            refused_at = refusal.get("refused_at") if isinstance(refusal.get("refused_at"), str) else state.get("failed_at")
            if not isinstance(refused_at, str) or not refused_at:
                refused_at = iso(now_dt)
            retry_ms = refusal.get("retry_after_ms")
            if not isinstance(retry_ms, int) or isinstance(retry_ms, bool) or retry_ms <= 0:
                retry_ms = default_opencode_retry_ms()
            try:
                retry_dt = parse_time(refused_at) + timedelta(milliseconds=retry_ms)
            except ValueError:
                retry_dt = None
            if retry_dt is not None:
                row["provider_out_until"] = iso(retry_dt)
                if write_state and row["new"] and retry_dt > now_dt:
                    prev = marks.get(provider)
                    if prev is None or retry_dt > prev[0]:
                        marks[provider] = (retry_dt, refused_at, retry_ms)
        failed.append(row)
        errors.append("worker {} failed: {}".format(slot["thread_id"], error))
    for provider, (_, refused_at, retry_ms) in sorted(marks.items()):
        mark_provider_out(provider, refused_at, retry_ms, errors)
    return {"checked": len(pairs), "failed": failed}


def idle_since(state):
    """When the worker's latest turn ended, when that worker is idle for worker_idle, else None."""
    if not isinstance(state, dict) or state.get("failed") is True:
        return None
    if state.get("status") not in ("completed", "interrupted") or state.get("pending_requests", 0) > 0:
        return None
    if not isinstance(state.get("last_turn_end"), str):
        return None
    try:
        return parse_time(state["last_turn_end"])
    except ValueError:
        return None


def issue_ref_parts(issue):
    repo, _, number = issue.rpartition("#")
    return repo, number


def idle_pr_merged(slot, repo, number, gh):
    """True when a PR of this slot's issue merged since the slot started. A PR URL on the slot is read directly;
    otherwise the merged PRs that name the issue with `Refs #N` are searched. Raises StepError."""
    ci_ref = slot.get("ci_ref")
    try:
        if isinstance(ci_ref, str) and ci_ref.startswith(("http://", "https://")):
            return json.loads(run(gh, ["pr", "view", ci_ref, "--json", "state"]))["state"] == "MERGED"
        started = parse_time(slot["started_at"]) if isinstance(slot.get("started_at"), str) else None
        listing = json.loads(run(gh, ["pr", "list", "-R", repo, "--state", "merged", "--search",
                                      "{} in:body".format(number), "--json", "number,mergedAt,body", "--limit", "30"]))
        pattern = re.compile(r"\bRefs\s+(?:[\w.-]+/[\w.-]+)?#{}(?!\d)".format(re.escape(number)), re.IGNORECASE)
        for pr in listing:
            if not pattern.search(pr.get("body") or ""):
                continue
            if started is None or parse_time(pr["mergedAt"]) >= started:
                return True
        return False
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise StepError("the pull requests were not readable: {}".format(exc))


def idle_blocker_closed(repo, number, ended, gh):
    """True when the issue's blockers are all closed and one closed after the worker's last turn ended: the wait
    the worker went idle on is over and nothing resumes it. Raises StepError."""
    try:
        blockers = json.loads(run(gh, ["api", "repos/{}/issues/{}/dependencies/blocked_by".format(repo, number)]))
        if not isinstance(blockers, list) or not blockers or any(b.get("state") != "closed" for b in blockers):
            return False
        return any(isinstance(b.get("closed_at"), str) and parse_time(b["closed_at"]) > ended for b in blockers)
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise StepError("the blockers were not readable: {}".format(exc))


def idle_checks_running(slot, gh):
    """True when an open PR that names this slot's issue with `Refs #N` has a check still queued or running. Such a
    worker is waiting on CI through its own PR watch, not idle (config#2130). Raises StepError."""
    repo, number = issue_ref_parts(slot["issue"])
    try:
        listing = json.loads(run(gh, ["pr", "list", "-R", repo, "--state", "open", "--search",
                                      "{} in:body".format(number), "--json", "number,body,statusCheckRollup",
                                      "--limit", "30"]))
        pattern = re.compile(r"\bRefs\s+(?:[\w.-]+/[\w.-]+)?#{}(?!\d)".format(re.escape(number)), re.IGNORECASE)
        for pr in listing:
            if not pattern.search(pr.get("body") or ""):
                continue
            for check in pr.get("statusCheckRollup") or []:
                if check.get("status") in PENDING_CHECK_STATUSES or check.get("state") == "PENDING":
                    return True
        return False
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise StepError("the open pull requests were not readable: {}".format(exc))


def idle_actionable(slot, ended, gh, errors):
    """`pr_merged`, `blocker_closed` or None for an idle running slot: the two ends a worker cannot see for itself
    (its PR merged, or the issue it waited on closed). A read that fails is an `errors` line and None."""
    repo, number = issue_ref_parts(slot["issue"])
    for reason, check in (("pr_merged", lambda: idle_pr_merged(slot, repo, number, gh)),
                          ("blocker_closed", lambda: idle_blocker_closed(repo, number, ended, gh))):
        try:
            if check():
                return reason
        except StepError as exc:
            errors.append("worker_idle {}: {}".format(slot["issue"], exc))
    return None


def idle_waiting_on_ci(slot, gh, errors):
    """True when the idle worker's open PR still has checks running. A failed read is an `errors` line and False,
    so the row is listed as before."""
    try:
        return idle_checks_running(slot, gh)
    except StepError as exc:
        errors.append("worker_idle {}: {}".format(slot["issue"], exc))
        return False


def worker_idle(command, host, seen, errors, now, gh=None):
    """The worker_idle step: {checked, idle[, error]}. See the module docstring (example_conf#1910).

    With `gh`, an idle worker whose PR merged or whose blocker closed is `actionable`: its key then carries the
    reason and a 30-minute bucket, so it is `new` again every bucket until the slot leaves `running` or the worker
    takes a turn (config#2474)."""
    pairs = running_worker_states(command, host, errors, "worker_idle")
    if pairs is None:
        return {"error": errors[-1]}
    handed = seen.get("worker_idle")
    handed = handed if isinstance(handed, list) else []
    idle = []
    for slot, state in pairs:
        if slot.get("report") or slot.get("state", "running") != "running":
            continue
        if snoozing(state, now):
            continue
        ended = idle_since(state)
        if ended is None or (now - ended).total_seconds() < IDLE_SECONDS:
            continue
        if gh and idle_waiting_on_ci(slot, gh, errors):
            continue
        key = "{} {} {}".format(slot["issue"], slot["thread_id"], state["last_turn_end"])
        row = {"issue": slot["issue"], "thread_id": slot["thread_id"], "host": slot["host"],
               "last_turn_end": state["last_turn_end"],
               "idle_minutes": int((now - ended).total_seconds() // 60)}
        actionable = idle_actionable(slot, ended, gh, errors) if gh else None
        if actionable:
            key = "{} {} {}".format(key, actionable, int(now.timestamp() // IDLE_REWAKE_SECONDS))
        row.update({"actionable": actionable, "key": key, "new": key not in handed})
        idle.append(row)
    return {"checked": len(pairs), "idle": idle}


def worker_stalled(command, host, seen, errors, now):
    """The worker_stalled step: {checked, stalled[, error]} (acme-org/config#2128).

    A running slot is stalled when its worker's latest provider turn is still `running`, no item has come from
    the thread for STALLED_SECONDS, and another run is queued behind it. worker_idle does not see it: that step
    reads only ended turns. `new` is false when DIR/wake.seen `worker_stalled` already holds the key."""
    pairs = running_worker_states(command, host, errors, "worker_stalled")
    if pairs is None:
        return {"error": errors[-1]}
    handed = seen.get("worker_stalled")
    handed = handed if isinstance(handed, list) else []
    stalled = []
    for slot, state in pairs:
        if slot.get("report") or slot.get("state", "running") != "running":
            continue
        if not isinstance(state, dict) or state.get("failed") is True or state.get("status") != "running":
            continue
        if not state.get("queued_runs") or snoozing(state, now):
            continue
        try:
            last_item = parse_time(state["last_item_at"])
        except (KeyError, TypeError, ValueError):
            continue
        quiet_seconds = (now - last_item).total_seconds()
        if quiet_seconds < STALLED_SECONDS:
            continue
        key = "{} {} {}".format(slot["issue"], slot["thread_id"], state["last_item_at"])
        stalled.append({"issue": slot["issue"], "thread_id": slot["thread_id"], "host": slot["host"],
                        "last_item_at": state["last_item_at"], "stalled_minutes": int(quiet_seconds // 60),
                        "queued_runs": state["queued_runs"], "key": key, "new": key not in handed})
    return {"checked": len(pairs), "stalled": stalled}


def snoozing(state, now):
    """True while the thread's T3 snooze is still ahead of `now` (example_conf#1770): the thread waits on
    purpose, so it is neither idle nor a dead worker."""
    try:
        return parse_time(state["snoozed_until"]) > now
    except (KeyError, TypeError, ValueError, AttributeError):
        return False


def snooze_wait(slot):
    """The planner's `wait` for one slot (scripts/snooze-waiting-threads.sh): awaiting_ci, needs_owner, blocked
    or none, read from the slot's state and its note, with no GitHub call. A park for a tool-approval prompt is
    `none`: the owner answers in that thread, so it is never snoozed (config#2243)."""
    state = slot.get("state") or "running"
    note = str(slot.get("note") or "")
    if state == "awaiting_ci":
        return "awaiting_ci"
    if state == "parked" and not note.startswith("approval waiting"):
        return "blocked" if note.startswith("blocked") else "needs_owner"
    return "none"


def snoozed(command, gh, host, errors, now):
    """The snoozed step: {checked, slots[, error]}. See the module docstring (example_conf#1770).

    A host whose T3 state cannot be read is left out of the list and adds no line of its own: worker_failed
    and worker_idle read the same state and report it, so the tick is never told twice and never snoozes on a
    guess."""
    quiet = []
    pairs = running_worker_states(command, host, quiet, "snoozed", all_slots=True)
    if pairs is None:
        errors.append(quiet[-1])
        return {"error": quiet[-1]}
    entries = []
    for slot, state in pairs:
        snoozed_until = state.get("snoozed_until") if isinstance(state, dict) else None
        if (slot.get("state") or "running") in ("awaiting_ci", "parked") or not snoozed_until:
            continue
        issue = slot["issue"]
        entries.append({"issue": issue, "thread_id": slot["thread_id"], "host": slot["host"],
                        "state": slot.get("state") or "running", "wait": snooze_wait(slot), "blocker_open": False,
                        "snoozed": snoozing({"snoozed_until": snoozed_until}, now),
                        "snoozed_until": snoozed_until,
                        "key": "{} {} {}".format(issue, slot["thread_id"], snoozed_until)})
    return {"checked": len(pairs), "slots": entries}


def approval_cleared(command, host, seen, errors):
    """The approval_cleared step: {waiting, cleared[, error]}. See the module docstring."""
    try:
        listing = json.loads(run(command, ["--slots", "parked"]))
        slots = listing["slots"]
        if not isinstance(slots, list):
            raise TypeError("slots is not a list")
    except StepError as exc:
        errors.append("approval_cleared: {}".format(exc))
        return {"error": errors[-1]}
    except (ValueError, KeyError, TypeError) as exc:
        errors.append("approval_cleared: the slot list was not readable: {}".format(exc))
        return {"error": errors[-1]}
    handed = seen.get("approval_cleared")
    handed = handed if isinstance(handed, list) else []
    waiting, cleared = 0, []
    db_path = t3_state_db()
    for slot in slots:
        if not isinstance(slot, dict) or slot.get("host") != host or not isinstance(slot.get("issue"), str) \
                or not isinstance(slot.get("thread_id"), str) or not slot["thread_id"] \
                or not str(slot.get("note") or "").startswith(APPROVAL_NOTE):
            continue
        try:
            count = pending_request_count(db_path, slot["thread_id"])
        except StepError as exc:
            errors.append("approval_cleared: {}".format(exc))
            return {"error": errors[-1]}
        if count:
            waiting += 1
            continue
        key = "{} {} {}".format(slot["issue"], slot["thread_id"], slot.get("updated_at"))
        cleared.append({"issue": slot["issue"], "thread_id": slot["thread_id"], "key": key, "new": key not in handed})
    return {"waiting": waiting, "cleared": cleared}


SECURITY_ALERTS_FILE = Path(".argus") / "dependabot-alerts.json"
SECURITY_ALERTS_WRITER = "homelab"
SECURITY_ALERTS_TIMEOUT_SECONDS = 30


def security_alerts_text(host):
    """The text of the alerts file scripts/dependabot-alerts.py writes on homelab (example_conf#1894, config#2009).

    The file is read here when this host has it. A WSL2 host that holds `direction` does not run the writer, so
    it reads homelab's copy over ssh, as the gate reads do. StepError when the file cannot be read: a missing
    file is a fault, not an empty set. An explicit TICK_PREP_SECURITY_ALERTS path is read only where it is.
    """
    explicit = os.environ.get("TICK_PREP_SECURITY_ALERTS")
    path = Path(explicit) if explicit else Path.home() / SECURITY_ALERTS_FILE
    if path.exists():
        try:
            return path.read_text()
        except OSError as exc:
            raise StepError("{}: {}".format(path.name, exc))
    if explicit or host == SECURITY_ALERTS_WRITER:
        raise StepError("{} does not exist".format(path))
    target = settings_ssh_target(host, SECURITY_ALERTS_WRITER)
    ssh = os.environ.get("TICK_PREP_SSH") or "ssh"
    remote = "cat ~/{}".format(SECURITY_ALERTS_FILE.as_posix())
    argv = shlex.split(ssh) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", target, remote]
    try:
        done = subprocess.run(argv, capture_output=True, text=True, check=False, timeout=SECURITY_ALERTS_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise StepError("{} could not be read from {}: {}".format(path.name, target, exc))
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        raise StepError("{} could not be read from {}: exited {}: {}".format(
            path.name, target, done.returncode, lines[-1] if lines else "no message"))
    return done.stdout


def security_alerts(seen, errors, host, held=False):
    """The security_alerts step: {alerts, truncated[, error]}. See the module docstring.

    The open high and critical alerts are one summary entry, never one entry per alert (example_conf#1894):
    the key is a hash of the open set, so the tick hears about a change in the set once and a 197-alert
    backlog is one line, not 19 batches of ten.
    """
    try:
        rows = json.loads(security_alerts_text(host))["alerts"]
        if not isinstance(rows, dict):
            raise TypeError("alerts is not an object")
    except (StepError, ValueError, KeyError, TypeError) as exc:
        errors.append("security_alerts: {}".format(exc))
        return {"error": errors[-1]}
    open_rows = {
        key: row for key, row in rows.items()
        if isinstance(row, dict) and row.get("severity") in SECURITY_SEVERITIES
    }
    if not open_rows:
        return {"alerts": [], "truncated": 0}
    handed = seen.get("security_alerts")
    handed = handed if isinstance(handed, list) else []
    digest = hashlib.sha256("\n".join(sorted(open_rows)).encode()).hexdigest()[:12]
    key = "security-summary {}".format(digest)
    summary = {
        "key": key,
        "count": len(open_rows),
        "repos": len({row.get("repo") or key.split(" ")[0] for row in open_rows.values()}),
        "without_issue": sum(1 for row in open_rows.values() if not row.get("issue")),
        "line": security_summary_line(open_rows, held=held),
        "new": key not in handed,
    }
    return {"alerts": [summary], "truncated": 0}


def standing_order_holds(directives_file, now):
    """True when a live `standing_orders` entry is in the effective directives: the filed issues may be held.
    False when there is no file or it cannot be read (trunk_health reports an unreadable file once)."""
    if not directives_file:
        return False
    try:
        entry = directives_effective.load_entry(directives_file)
        data, _, _ = directives_effective.effective(directives_effective.entry_data(entry), now)
    except ValueError:
        return False
    return bool(directives_effective.live_standing_orders(data, now))


FILED_ACTION = "Action: the AFK loop works the filed issues."
HELD_ACTION = ("Action: a standing order is live and may hold the filed issues, so they may not be worked. "
               "Decide whether to lift it.")


def security_summary_line(open_rows, held=False):
    """The one `CRITICAL:` line for the open set: counts, packages largest first, and the issue gap.
    `held` says a live standing order may stop the filed issues being worked, so the line asks for a decision."""
    per_package = {}
    for row in open_rows.values():
        for package in str(row.get("package") or "?").split(", "):
            per_package[package] = per_package.get(package, 0) + 1
    ranked = sorted(per_package.items(), key=lambda item: (-item[1], item[0]))
    groups = ", ".join("{} x{}".format(name, count) for name, count in ranked[:SECURITY_PACKAGES_SHOWN])
    more = len(ranked) - SECURITY_PACKAGES_SHOWN
    if more > 0:
        groups += ", +{} more package{}".format(more, "" if more == 1 else "s")
    count = len(open_rows)
    repos = len({row.get("repo") for row in open_rows.values() if row.get("repo")})
    without_issue = sum(1 for row in open_rows.values() if not row.get("issue"))
    gap = "; {} without a filed issue".format(without_issue) if without_issue else ""
    return ("CRITICAL: {count} open critical/high Dependabot alert{s} in {repos} repo{rs} ({groups}){gap}. "
            "{action}").format(
        count=count, s="" if count == 1 else "s", repos=repos, rs="" if repos == 1 else "s", groups=groups, gap=gap,
        action=HELD_ACTION if held else FILED_ACTION)


def promotion_repos(gh):
    """The deploy repos, in list order. TICK_PREP_PROMOTION_REPOS (a file) when set, else example_hub's `deploy`
    branch read through gh: never a local checkout, which can sit on an old commit (example_conf#1585).
    Raises StepError."""
    override = os.environ.get("TICK_PREP_PROMOTION_REPOS")
    if override:
        try:
            text = Path(override).read_text()
        except OSError as exc:
            raise StepError("the deploy repo list could not be read ({})".format(exc.strerror or exc))
    else:
        try:
            body = json.loads(run(gh, ["api", "repos/" + require_setting("AGENT_LOOP_HUB_REPO") + "/contents/" + PROMOTION_REPOS_PATH + "?ref=deploy"]))
            text = base64.b64decode(body["content"]).decode()
        except (StepError, ValueError, KeyError, TypeError, binascii.Error) as exc:
            raise StepError("the deploy repo list could not be read ({})".format(exc))
    repos = []
    for line in text.splitlines():
        name = line.split("#", 1)[0].strip()
        if name and name not in repos:
            repos.append(name)
    return repos


def short_name(repo):
    return repo.rsplit("/", 1)[-1]


def deploy_branch_missing(repo, gh):
    """True only when GitHub says `repo` has no `deploy` branch (a 404): a repo never promoted. Any other failure is False."""
    try:
        run(gh, ["api", "repos/{}/branches/deploy".format(repo)])
    except StepError as exc:
        return "404" in str(exc)
    return False


def repo_archived(repo, gh):
    """True only when GitHub says `repo` is archived. An unreadable answer is False: a repo is never dropped on a guess."""
    try:
        return run(gh, ["api", "repos/{}".format(repo), "--jq", ".archived"]).strip() == "true"
    except StepError:
        return False


GRAPHQL_REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HEADS_FIELDS = ('isArchived main: ref(qualifiedName: "refs/heads/main") { target { oid } } '
                'deploy: ref(qualifiedName: "refs/heads/deploy") { compare(headRef: "refs/heads/main") { status aheadBy } }')


def read_heads(repos, gh):
    """{repo: {archived, main, has_deploy, status, ahead_by}} for `repos`, read in one GraphQL query per owner
    (example_conf#1726): the archived flag, main's head, whether `deploy` exists and what `deploy...main` says,
    where the REST reads took three calls a repo. `status` is lower-case (ahead, behind, diverged, identical), None
    when GitHub could not compare. An owner whose query fails, or answers nothing for a repo, is left out and its
    repos are read one at a time, as before."""
    by_owner = {}
    for repo in repos:
        if GRAPHQL_REPO.match(repo):
            by_owner.setdefault(repo.split("/")[0], []).append(repo)
    heads = {}
    for owner, names in by_owner.items():
        query = "query { " + " ".join('r{}: repository(owner: "{}", name: "{}") {{ {} }}'.format(
            index, owner, name.split("/")[1], HEADS_FIELDS) for index, name in enumerate(names)) + " }"
        try:
            data = json.loads(run(gh, ["api", "graphql", "-f", "query=" + query], owner=owner))["data"]
            for index, name in enumerate(names):
                node = data.get("r{}".format(index))
                if not isinstance(node, dict):
                    continue
                deploy = node.get("deploy")
                compare = deploy.get("compare") if isinstance(deploy, dict) else None
                main = node.get("main")
                heads[name] = {
                    "archived": bool(node.get("isArchived")),
                    "main": main["target"]["oid"] if isinstance(main, dict) and isinstance(main.get("target"), dict) else None,
                    "has_deploy": isinstance(deploy, dict),
                    "status": str(compare["status"]).lower() if isinstance(compare, dict) and compare.get("status") else None,
                    "ahead_by": int(compare.get("aheadBy") or 0) if isinstance(compare, dict) else 0}
        except (StepError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return heads


def rest_head_state(repo, gh):
    """(main's head, the `deploy...main` status, ahead_by, files) read the REST way, or None for a repo with no
    `deploy` branch. `files` is the compare response's `files` list, or None when absent. Raises StepError."""
    head = json.loads(run(gh, ["api", "repos/{}/branches/main".format(repo)]))["commit"]["sha"]
    try:
        compared = json.loads(run(gh, ["api", "repos/{}/compare/deploy...{}?per_page=1".format(repo, head)]))
    except StepError as compare_exc:
        if "404" in str(compare_exc) and deploy_branch_missing(repo, gh):
            return None
        raise
    return head, compared["status"], int(compared.get("ahead_by") or 0), compared.get("files")


def heads_state(info):
    """What read_heads found, as rest_head_state gives it: the 4-tuple (files None: GraphQL carries none), None for
    no `deploy` branch, or False when the answer does not settle the repo (no main, or a deploy GitHub could not
    compare), which is read the REST way."""
    if not info or not info.get("main"):
        return False
    if not info.get("has_deploy"):
        return None
    if info.get("status") not in ("ahead", "behind", "diverged", "identical"):
        return False
    return info["main"], info["status"], info["ahead_by"], None


def range_has_deploy_benefit(repo, head, gh, files=None, fetched=False):
    """True when `deploy...<head>` changes something that deploys (scripts/deploy_benefit.py, example_conf#1554),
    or when the file list could not be read (never drop a candidate on a guess) or hit GitHub's 300-file cap."""
    if not fetched:
        try:
            compared = json.loads(run(gh, ["api", "repos/{}/compare/deploy...{}?per_page=1".format(repo, head)]))
        except (StepError, ValueError, TypeError):
            return True
        files = compared.get("files") if isinstance(compared, dict) else None
    if not isinstance(files, list):
        return True
    if len(files) >= COMPARE_FILES_CAP:
        return True
    paths = [item["filename"] for item in files if isinstance(item, dict) and isinstance(item.get("filename"), str)]
    return deploy_benefit.has_deploy_benefit(paths)


def promotion_repo_state(candidates, gh, heads=None):
    """(repo, head, status, ahead_by, files, files_fetched, problem) for one repo, tried under each owner name in
    turn: the first that answers wins. `repo` is None for a repo to skip: an archived one (it cannot deploy, so a
    flag for it would only hold forever, example_conf#1580), or one with no `deploy` branch that has never been
    promoted (example_conf#1484). `status` is `deploy...main` (`ahead`, `behind`, `diverged` or `identical`).
    `heads` is read_heads' answer: a repo in it costs no read here. `problem` is an `errors` line when nothing
    answered."""
    problem = None
    for repo in candidates:
        info = (heads or {}).get(repo)
        if info is not None:
            if info["archived"]:
                continue
        elif repo_archived(repo, gh):
            continue
        try:
            state = heads_state(info)
            fetched = False
            if state is False:
                state = rest_head_state(repo, gh)
                fetched = True
            if state is None:
                return None, None, None, 0, None, False, None
            head, status, ahead_by, files = state
            return repo, head, status, ahead_by, files, fetched, None
        except (StepError, ValueError, KeyError, TypeError) as exc:
            problem = problem or "{}: {}".format(repo, exc)
    return None, None, None, 0, None, False, problem


def head_is_green(repo, head, gh):
    """(green, error or None) for one head SHA's run list: every run finished green."""
    try:
        outcome, _ = check_outcome(head, repo, gh)
    except (StepError, ValueError, KeyError, TypeError) as exc:
        return False, "{}: {}".format(repo, exc)
    return outcome == "green", None


def unflagged_repo(candidates, gh, heads=None):
    """(entry or None, error or None, ahead or None) for one repo, tried under each owner name in turn: the first
    that answers wins. `ahead` is the repo's head when main is ahead of deploy, whatever its checks, slots or
    deploy benefit, so the work order can list every enabled repo ahead of deploy with no flag (config#2609).
    A repo with no `deploy` branch has never been promoted: it is skipped, not an error (example_conf#1484).
    An archived repo is skipped too: it cannot deploy, so a flag for it would only hold forever (example_conf#1580).
    A CI, test or README-only `deploy...main` range is skipped too: no deploy benefit (example_conf#1554).
    `heads` is read_heads' answer: a repo in it costs no head read here."""
    repo, head, status, ahead_by, files, fetched, problem = promotion_repo_state(candidates, gh, heads)
    if problem:
        return None, "unflagged {}".format(problem), None
    if repo is None:
        return None, None, None
    if status == "diverged":
        return None, "unflagged {}: deploy has diverged from main, so it cannot be fast-forwarded".format(repo), None
    if status != "ahead":
        return None, None, None
    ahead = {"repo": repo, "sha": head, "short_sha": head[:7], "ahead_by": ahead_by}
    green, problem = head_is_green(repo, head, gh)
    if problem:
        return None, "unflagged {}".format(problem), ahead
    if not green:
        return None, None, ahead
    if not range_has_deploy_benefit(repo, head, gh, files=files, fetched=fetched):
        return None, None, ahead
    return {"repo": repo, "sha": head, "short_sha": head[:7], "ahead_by": ahead_by,
            "key": "{} {}".format(repo, head)}, None, ahead


def unflagged(gh, flags, seen, errors):
    """The unflagged and stale_flag steps: {repos, stale, ahead} or {error}. A running slot does not hold a repo
    (example_conf#2661): a safe green head is offered to the tick at once, as the flag is only the owner's approval."""
    if not isinstance(flags, dict) or not isinstance(flags.get("open"), list):
        return {"error": "unflagged: the open flags are unknown (the flags step reports why)"}
    try:
        listed_repos = promotion_repos(gh)
    except StepError as exc:
        errors.append("unflagged: {}".format(exc))
        return {"error": errors[-1]}
    flagged = {}
    for flag in flags["open"]:
        if isinstance(flag, dict) and isinstance(flag.get("repo"), str) and isinstance(flag.get("sha"), str):
            flagged.setdefault(short_name(flag["repo"]), flag)
    names = {}
    for repo in listed_repos:
        names.setdefault(short_name(repo), []).append(repo)
    todo = [candidates for name, candidates in names.items() if name not in flagged]
    stale_todo = [(names[name], flag) for name, flag in flagged.items() if name in names]
    heads = read_heads([repo for candidates in todo for repo in candidates]
                       + [repo for candidates, _ in stale_todo for repo in candidates], gh)
    with ThreadPoolExecutor(max_workers=HEALTH_PARALLEL) as pool:
        results = list(pool.map(lambda candidates: unflagged_repo(candidates, gh, heads), todo))
    handed = seen.get("unflagged")
    handed = handed if isinstance(handed, list) else []
    found, ahead_rows = [], []
    for entry, problem, ahead in results:
        if problem:
            errors.append(problem)
        if ahead:
            ahead_rows.append(ahead)
        if entry:
            entry["new"] = entry["key"] not in handed
            found.append(entry)
    handed_stale = seen.get("stale_flag")
    handed_stale = handed_stale if isinstance(handed_stale, list) else []
    stale = []
    for candidates, flag in stale_todo:
        repo, head, status, ahead_by, _, _, problem = promotion_repo_state(candidates, gh, heads)
        if problem:
            errors.append("stale_flag {}".format(problem))
            continue
        if repo is None:
            continue
        if status == "diverged":
            errors.append("stale_flag {}: deploy has diverged from main, so it cannot be fast-forwarded".format(repo))
            continue
        # The card is stale only when main has moved past it: the same SHA is the current card, and a deploy
        # that already holds main's head (behind or identical) needs no replacement.
        if status != "ahead" or same_sha(flag["sha"], head):
            continue
        green, problem = head_is_green(repo, head, gh)
        if problem:
            errors.append("stale_flag {}".format(problem))
            continue
        if not green:
            continue
        key = "{} {} {}".format(repo, flag["sha"], head)
        stale.append({"repo": repo, "flag_sha": flag["sha"], "short_flag_sha": flag["sha"][:7],
                      "sha": head, "short_sha": head[:7], "ahead_by": ahead_by, "key": key,
                      "new": key not in handed_stale})
    return {"repos": found, "stale": stale,
            "ahead": sorted(ahead_rows, key=lambda row: row["repo"])}


def comment_time(comment):
    try:
        return parse_time(str(comment.get("createdAt")))
    except ValueError:
        return None


def hygiene_pass(gh, errors):
    """The hygiene_pass step: {issue, url, state, since}, None, or {error} (config#1616). See the module docstring."""
    try:
        rows = json.loads(run(gh, ["issue", "list", "-R", HYGIENE_BATCH_REPO, "--state", "open",
                                   "--limit", str(HYGIENE_BATCH_LIMIT), "--json", "number,url,title,labels,updatedAt"]))
    except (StepError, ValueError) as exc:
        errors.append("hygiene_pass: {}".format(exc))
        return {"error": errors[-1]}
    passes = []
    for issue in rows if isinstance(rows, list) else []:
        if not isinstance(issue, dict) or not isinstance(issue.get("number"), int):
            continue
        states = [str(label.get("name", ""))[len(HYGIENE_LABEL_PREFIX):] for label in issue.get("labels") or []
                  if isinstance(label, dict) and str(label.get("name", "")).startswith(HYGIENE_LABEL_PREFIX)]
        states = sorted(state for state in states if state in HYGIENE_STATES)
        if not states:
            continue
        try:
            since = parse_time(str(issue.get("updatedAt")))
        except ValueError:
            continue
        passes.append({
            "issue": "{}#{}".format(HYGIENE_BATCH_REPO, issue["number"]),
            "url": issue.get("url"),
            "state": states[0],
            "since": iso(since),
            "_since": since,
        })
    if not passes:
        return None
    newest = max(passes, key=lambda entry: entry["_since"])
    del newest["_since"]
    return newest


def comment_first_line(comment):
    body = comment.get("body")
    if not isinstance(body, str) or not body.strip():
        return ""
    return body.strip().splitlines()[0]


def trusted_logins():
    """The lower-cased logins of trusted-issue-authors.json, beside this file."""
    data = json.loads((HERE / "trusted-issue-authors.json").read_text(encoding="utf-8"))
    logins = data.get("trusted_authors") if isinstance(data, dict) else None
    if not isinstance(logins, list):
        raise ValueError("trusted-issue-authors.json has no trusted_authors list")
    return {str(login).lower() for login in logins if login}


def authored_by(item, trusted):
    """True when a `gh --json` issue or comment was written by one of `trusted`."""
    return str((item.get("author") or {}).get("login") or "").lower() in trusted


def hygiene_answered(gh, seen, errors):
    """The hygiene_answered step: {batches} or {error}. See the module docstring (example_conf#1824).

    Only a trusted author (hooks/trusted-issue-authors.json) can open a batch or answer it: an approved
    batch drives the tick, and anyone can open an issue on a public repository. Fails closed."""
    try:
        trusted = trusted_logins()
        rows = json.loads(run(gh, ["issue", "list", "-R", HYGIENE_BATCH_REPO, "--state", "open",
                                   "--limit", str(HYGIENE_BATCH_LIMIT), "--json", "number,url,title,comments,author"]))
    except (StepError, ValueError, OSError) as exc:
        errors.append("hygiene_answered: {}".format(exc))
        return {"error": errors[-1]}
    handed = seen.get("hygiene_answered")
    handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
    batches = []
    for issue in rows if isinstance(rows, list) else []:
        if not isinstance(issue, dict) or not isinstance(issue.get("number"), int):
            continue
        if HYGIENE_BATCH_TITLE not in str(issue.get("title", "")).lower() or not authored_by(issue, trusted):
            continue
        comments = [c for c in issue.get("comments") or []
                    if isinstance(c, dict) and comment_time(c) is not None and authored_by(c, trusted)]
        answers = [comment_time(c) for c in comments if ANSWER_LINE.match(comment_first_line(c))]
        applied = [comment_time(c) for c in comments if HYGIENE_APPLIED_LINE.match(comment_first_line(c))]
        if not answers:
            continue
        answered_at = max(answers)
        applied_at = max(applied) if applied else None
        if applied_at is not None and applied_at >= answered_at:
            continue
        key = "{}#{} {}".format(HYGIENE_BATCH_REPO, issue["number"], iso(answered_at))
        batches.append({
            "issue": "{}#{}".format(HYGIENE_BATCH_REPO, issue["number"]),
            "url": issue.get("url"),
            "answered_at": iso(answered_at),
            "applied_at": iso(applied_at) if applied_at is not None else None,
            "key": key,
            "new": key not in handed,
        })
    return {"batches": batches}


def overnight_from_hour():
    try:
        return int(os.environ.get("TICK_PREP_OVERNIGHT_FROM_HOUR", OVERNIGHT_FROM_HOUR))
    except ValueError:
        return OVERNIGHT_FROM_HOUR


def session_log_path(date):
    return "~/.argus/session-tasks-daily-logs/{}.log".format(date)


def session_log_text(host, date):
    """The tail of the homelab session-tasks run log for `date`, or None when there is no such log (yet).
    Read locally on homelab (TICK_PREP_SESSION_LOGS), else over ssh to it. Raises StepError when homelab
    cannot be reached or the read fails for another reason than a missing file."""
    if host == "homelab":
        directory = Path(os.environ.get("TICK_PREP_SESSION_LOGS") or Path.home() / ".argus" / "session-tasks-daily-logs")
        try:
            with open(directory / "{}.log".format(date), "rb") as handle:
                handle.seek(0, os.SEEK_END)
                handle.seek(max(0, handle.tell() - OVERNIGHT_LOG_TAIL))
                return handle.read().decode(errors="replace")
        except FileNotFoundError:
            return None
        except OSError as exc:
            raise StepError("the run log could not be read: {}".format(exc.strerror or exc))
    ssh = os.environ.get("TICK_PREP_SSH") or "ssh"
    target = os.environ.get("TICK_PREP_SSH_HOMELAB") or "homelab"
    remote = 'tail -c {} "$HOME/.argus/session-tasks-daily-logs/{}.log"'.format(OVERNIGHT_LOG_TAIL, date)
    try:
        done = subprocess.run(shlex.split(ssh) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", target, remote],
                              capture_output=True, text=True, check=False, timeout=STEP_TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise StepError("the run log could not be read over ssh: {}".format(exc))
    if done.returncode == SSH_FAILED:
        lines = done.stderr.strip().splitlines()
        raise StepError("homelab is unreachable over ssh: {}".format(lines[-1] if lines else "no message"))
    return done.stdout if done.returncode == 0 else None


def parse_heartbeat(text, date):
    """{lines, total, log} from the last `=== heartbeat (` block of a run log, or None when there is none.
    `lines` keeps the ❌ and ⚠️ lines (the ones the owner is told about); `total` counts every line."""
    rows = text.splitlines()
    starts = [i for i, row in enumerate(rows) if row.startswith(HEARTBEAT_HEAD)]
    if not starts:
        return None
    block = []
    for row in rows[starts[-1] + 1:]:
        if not row.strip():
            break
        block.append(row)
    kept = [row[:LINE_CAP] for row in block if row.startswith(("❌", "⚠"))]
    return {"lines": kept, "total": len(block), "log": session_log_path(date)}


def overnight_consolidation(gh):
    """{pr, url, created_at, open_findings} for the open memory-consolidation PR, {pr: None} when none, or {error}."""
    try:
        prs = json.loads(run(gh, ["pr", "list", "--repo", OVERNIGHT_CONSOLIDATION_REPO, "--head", OVERNIGHT_CONSOLIDATION_BRANCH,
                                  "--state", "open", "--json", "number,url,createdAt", "--limit", "1"]))
        if not isinstance(prs, list):
            raise TypeError("the PR list is not a list")
        if not prs:
            return {"pr": None}
        pr = prs[0]
        manifest = json.loads(base64.b64decode(run(gh, [
            "api", "repos/{}/contents/.consolidation/manifest.json?ref={}".format(
                OVERNIGHT_CONSOLIDATION_REPO, OVERNIGHT_CONSOLIDATION_BRANCH), "--jq", ".content"])))
        if not isinstance(manifest, list):
            raise TypeError("the manifest is not a list")
        # Open means it still wants a decision: proposed, or downgraded to a judgment call (hooks/carryover-signal.sh).
        open_findings = sum(1 for e in manifest if isinstance(e, dict) and e.get("state") in ("proposed", "needs-judgment"))
        return {"pr": pr["number"], "url": pr["url"], "created_at": pr.get("createdAt"), "open_findings": open_findings}
    except StepError as exc:
        return {"error": str(exc)}
    except (ValueError, KeyError, TypeError, binascii.Error) as exc:
        return {"error": "the consolidation PR was not readable: {}".format(exc)}


def read_briefing(date, host):
    """Today's briefing as the ops hub's GET /briefings/<date> answers it. TICK_PREP_BRIEFING (a command run as
    `<cmd> <date>`, printing the JSON) replaces the read. Raises StepError."""
    command = os.environ.get("TICK_PREP_BRIEFING")
    if command:
        return json.loads(run(command, [date]))
    request = urllib.request.Request("{}/briefings/{}".format(board_base(host), date),
                                     headers={"Authorization": "Bearer " + board_token()})
    try:
        with urllib.request.urlopen(request, timeout=BOARD_TIMEOUT_SECONDS) as response:
            return json.load(response)
    except (OSError, http.client.HTTPException, ValueError) as exc:
        raise StepError("the briefing could not be read: {}".format(exc))


def overnight_briefing_flags(date, host):
    """{items: [{title, url, reason}], total} from the briefing's `ops` rows with section `flagged` (example_conf#1511), or {error}."""
    try:
        briefing = read_briefing(date, host)
    except (StepError, ValueError) as exc:
        return {"error": "the briefing could not be read: {}".format(exc)}
    ops = briefing.get("ops") if isinstance(briefing, dict) else None
    if not isinstance(ops, list):
        return {"error": "the briefing has no `ops` list"}
    items = [
        {
            "title": str(row.get("title") or "")[:TITLE_CAP],
            "url": row.get("url"),
            "reason": str(row.get("detail") or "")[:LINE_CAP],
        }
        for row in ops
        if isinstance(row, dict) and row.get("section") == BRIEFING_FLAGGED_SECTION
    ]
    return {"items": items[:OVERNIGHT_LIST_CAP], "total": len(items)}


def overnight_stars(gh, since):
    """{repos: [{repo, url, description, starred_at}]} starred after `since` (newest first, the API's order), or {error}."""
    try:
        stars = json.loads(run(gh, ["api", "user/starred?per_page=30", "-H", "Accept: application/vnd.github.star+json"]))
        if not isinstance(stars, list):
            raise TypeError("the star list is not a list")
        repos = [{"repo": s["repo"]["full_name"], "url": s["repo"].get("html_url"),
                  "description": str(s["repo"].get("description") or "")[:LINE_CAP], "starred_at": s["starred_at"]}
                 for s in stars if isinstance(s, dict) and parse_time(s["starred_at"]) > since]
    except StepError as exc:
        return {"error": str(exc)}
    except (ValueError, KeyError, TypeError) as exc:
        return {"error": "the star list was not readable: {}".format(exc)}
    return {"repos": repos[:OVERNIGHT_LIST_CAP], "total": len(repos)}


def overnight_captures(since):
    """{files: [names]} of capture files in the inbox changed after `since`, or {error}."""
    try:
        directory = Path(require_setting("TICK_PREP_CAPTURE_DIR"))
    except RuntimeError as exc:
        return {"error": str(exc)}
    try:
        found = sorted(entry.name for entry in directory.iterdir()
                       if CAPTURE_NAME.search(entry.name) and entry.is_file()
                       and datetime.fromtimestamp(entry.stat().st_mtime, timezone.utc) > since)
    except OSError as exc:
        return {"error": "the capture inbox could not be read: {}".format(exc.strerror or exc)}
    return {"files": found[:OVERNIGHT_LIST_CAP], "total": len(found)}


def overnight(state_dir, now, host, gh, seen, low, errors):
    """The overnight step: {date, key, due, new[, since, heartbeat, consolidation, briefing_flags, stars, captures]}.
    See the module docstring."""
    local = now.astimezone(SYDNEY)
    date = local.strftime("%Y-%m-%d")
    key = "overnight {}".format(date)
    entry = {"date": date, "key": key, "due": False, "new": False}
    if not holds_direction(state_dir):
        entry["skipped"] = "not_holder"
        return entry
    handed = seen.get("overnight")
    if local.hour < overnight_from_hour() or (isinstance(handed, list) and key in handed):
        return entry
    problem = None
    try:
        text = session_log_text(host, date)
    except StepError as exc:
        text, problem = None, str(exc)
    heartbeat = parse_heartbeat(text, date) if text is not None else None
    if heartbeat is None:
        # The run may still be going. From 09:00 wake anyway, with the heartbeat part in error, for the model
        # to look at the run log by hand; from 12:00 a day with no heartbeat is left to the failure notifier.
        if not OVERNIGHT_GIVE_UP_FROM <= local.hour < OVERNIGHT_GIVE_UP_UNTIL:
            return entry
        heartbeat = {"error": problem or "no heartbeat in {} for {}".format(session_log_path(date), date)}
        errors.append("overnight heartbeat: {}".format(heartbeat["error"]))
    # About to wake: the shared record says whether the other host's tick already reviewed this date (a failover
    # and a reclaim). Unreadable, it waits like a missing run log until 09:00, then wakes with a line in errors.
    try:
        if key in overnight_seen.read_keys(host):
            return entry
    except overnight_seen.SeenError as exc:
        if local.hour < OVERNIGHT_GIVE_UP_FROM:
            return entry
        errors.append("overnight shared record: {}".format(exc))
    try:
        since = parse_time(str(seen.get("overnight_at")))
    except ValueError:
        since = now - DEFAULT_LOOKBACK
    entry.update({"due": True, "new": True, "since": iso(since), "heartbeat": heartbeat})
    skipped = {"skipped": "rate_limit"}
    entry["consolidation"] = dict(skipped) if low else overnight_consolidation(gh)
    entry["briefing_flags"] = overnight_briefing_flags(date, host)
    entry["stars"] = dict(skipped) if low else overnight_stars(gh, since)
    entry["captures"] = overnight_captures(since)
    for part in ("consolidation", "briefing_flags", "stars", "captures"):
        if "error" in entry[part]:
            errors.append("overnight {}: {}".format(part, entry[part]["error"]))
    return entry


def rate_floor():
    try:
        return int(os.environ.get("TICK_PREP_RATE_FLOOR", RATE_FLOOR))
    except ValueError:
        return RATE_FLOOR


def rate_limit(gh):
    """The rate_limit entry (see the module docstring): the core quota and whether it is below the floor."""
    floor = rate_floor()
    try:
        core = json.loads(run(gh, ["api", "rate_limit"]))["resources"]["core"]
        remaining, limit, reset = int(core["remaining"]), int(core["limit"]), int(core["reset"])
    except StepError as exc:
        return {"error": "rate_limit: {}".format(exc), "floor": floor, "low": False}
    except (ValueError, KeyError, TypeError) as exc:
        return {"error": "rate_limit: the answer was not readable: {}".format(exc), "floor": floor, "low": False}
    entry = {"remaining": remaining, "limit": limit, "reset": iso(datetime.fromtimestamp(reset, timezone.utc)),
             "floor": floor, "low": remaining < floor}
    if isinstance(core.get("used"), int):
        entry["used"] = core["used"]
    if entry["low"]:
        entry["skipped"] = list(RATE_SKIPPED)
        entry["line"] = "GitHub core quota low: {} of {} left, resets {}; skipped {}".format(
            remaining, limit, datetime.fromtimestamp(reset, timezone.utc).astimezone(SYDNEY).strftime("%H:%M %Z"),
            ", ".join(RATE_SKIPPED))
    return entry


def ledger_lines():
    try:
        return max(2, int(os.environ.get("TICK_PREP_LEDGER_LINES", LEDGER_LINES)))
    except ValueError:
        return LEDGER_LINES


HTTP_LOG_START = 0
HTTP_CALLER = "tick-prep"


def http_log_path():
    return gh_etag.cache_dir() / gh_etag.LOG_NAME


def mark_http_log():
    """Where the cached reads' request log stands as the pass starts, so the ledger totals only this pass."""
    global HTTP_LOG_START
    os.environ.setdefault("GH_ETAG_CALLER", HTTP_CALLER)
    try:
        HTTP_LOG_START = http_log_path().stat().st_size
    except OSError:
        HTTP_LOG_START = 0


def http_tally():
    """{status: requests} of the HTTP requests this pass's cached reads made (hooks/gh_etag.py's log, lines of this
    caller since the pass started): a 200 cost one core request, a 304 none. {} when there were none."""
    try:
        with open(http_log_path(), "rb") as handle:
            handle.seek(HTTP_LOG_START)
            lines = handle.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return {}
    tally = {}
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict) and row.get("caller") == HTTP_CALLER and isinstance(row.get("status"), int):
            tally[str(row["status"])] = tally.get(str(row["status"]), 0) + 1
    return dict(sorted(tally.items()))


def record_ledger(state_dir, caller, now, rate):
    """Append this pass's quota and gh-call tally to DIR/gh-quota.log (example_conf#1698), newest last, capped."""
    line = {"at": iso(now), "caller": caller, "auth": AUTH}
    if "error" in rate:
        line["error"] = rate["error"]
        line["floor"] = rate["floor"]
    else:
        line.update({"remaining": rate["remaining"], "limit": rate["limit"], "used": rate.get("used"),
                     "reset": rate["reset"], "floor": rate["floor"], "low": rate["low"],
                     "skipped": rate.get("skipped", [])})
    line.update({"gh_calls": sum(CALLS.values()), "calls": dict(sorted(CALLS.items())),
                 "other_calls": dict(sorted(OTHER_CALLS.items()))})
    tally = http_tally()
    if tally:
        line["http"] = tally
    path = Path(state_dir) / "gh-quota.log"
    try:
        kept = path.read_text().splitlines() if path.exists() else []
    except OSError:
        kept = []
    kept = (kept + [json.dumps(line, sort_keys=True)])[-ledger_lines():]
    write_private(path, "\n".join(kept) + "\n")


def hygiene_slot(now):
    """The most recent Wednesday or Sunday HYGIENE_FROM_HOUR:00 Sydney at or before `now`."""
    local = now.astimezone(SYDNEY)
    for back in range(8):
        day = (local - timedelta(days=back)).date()
        if day.weekday() not in HYGIENE_DAYS:
            continue
        slot = datetime(day.year, day.month, day.day, HYGIENE_FROM_HOUR, tzinfo=SYDNEY)
        if slot <= local:
            return slot.astimezone(timezone.utc)
    raise ValueError("no hygiene slot within 8 days of {}".format(now))


def holds_direction(state_dir):
    """False when the last answer loop-wake saved for the direction role told this thread it holds no lease.

    loop-state answers a non-holder with a quiet primary_alive (a homelab standby while the primary lives)
    or not_holder. A missing, unreadable or other record counts as holding: loop-wake still sends a
    non-holder no tick (example_conf#1279), so a wrong yes costs a held-back order, never a second child.
    """
    answer = read_json_file(Path(state_dir) / "direction.json").get("answer")
    reason = answer.get("reason") if isinstance(answer, dict) else None
    return reason not in ("primary_alive", "not_holder")


def hygiene_due(state_dir, now):
    local = now.astimezone(SYDNEY)
    if HYGIENE_QUIET_FROM <= (local.hour, local.minute) < HYGIENE_QUIET_UNTIL:
        return False
    try:
        return parse_time((state_dir / "hygiene.last").read_text()) < hygiene_slot(now)
    except (OSError, ValueError):
        return True


def read_since(state_dir, now):
    try:
        return parse_time((state_dir / "wave-check.since").read_text())
    except (OSError, ValueError):
        return now - DEFAULT_LOOKBACK


def build(state_dir, now, directives_file=None, write_state=True, host="wsl2"):
    backlog = os.environ.get("TICK_PREP_BACKLOG") or "python3 {}".format(shlex.quote(str(HERE / "backlog-labels.py")))
    gh = os.environ.get("TICK_PREP_GH") or "gh"
    slots_command = os.environ.get("TICK_PREP_SLOTS") or "python3 {}".format(shlex.quote(str(HERE / "directives_effective.py")))
    stale_check = os.environ.get("TICK_PREP_T3_STALE") or "python3 {}".format(shlex.quote(str(HERE / "t3-stale.py")))
    errors, reasons = [], []
    order = {"version": 1, "gathered_at": iso(now)}
    order["rate_limit"] = rate_limit(gh)
    low = bool(order["rate_limit"].get("low"))
    skipped = {"skipped": "rate_limit"}

    rows = None
    try:
        rows = read_rows(backlog)
    except StepError as exc:
        errors.append("backlog rows: {}".format(exc))
    if rows is None:
        order["wave_check"] = {"error": errors[-1]}
        order["map_close"] = {"error": errors[-1]}
    else:
        w1_cap = read_w1_cap(directives_file, now, errors)
        topup_seen = read_topup_seen(state_dir, now) if w1_cap is not None else {}
        order["wave_check"] = wave_check(rows, read_since(state_dir, now), now, w1_cap, topup_seen)
        if order["wave_check"]["issues"] or order["wave_check"].get("topup"):
            reasons.append("wave_check")
        if write_state and order["wave_check"].get("topup") and holds_direction(state_dir):
            record_topup(state_dir, now, topup_seen, order["wave_check"]["topup"], errors)
        order["map_close"] = dict(skipped) if low else cached_map_close(state_dir, rows, gh, errors, write_state)
        if order["map_close"].get("candidates"):
            reasons.append("map_close")

    if directives_file:
        order["trunk_health"] = dict(skipped) if low else trunk_health(directives_file, state_dir, now, write_state, errors, gh)
        if isinstance(order["trunk_health"], list) and any(e["verdict"] in ("fail", "soft") and e["new"] for e in order["trunk_health"]):
            reasons.append("trunk_health")

    order["flags"] = flag_watch(state_dir, now, gh, write_state, errors, host)

    order["t3_stale"] = t3_stale(stale_check, state_dir, host, now, write_state, errors)

    order["settings_drift"] = settings_drift(host, errors, state_dir, now, write_state)

    seen = read_json_file(state_dir / "wake.seen")
    followup_seen = seen.get("promoted_followup")
    if isinstance(order["flags"], dict) and not isinstance(followup_seen, list):
        followup_seen = []
    if isinstance(order["flags"], dict) and any(
            key not in followup_seen for key in order["flags"].get("decision_queue_keys") or []):
        reasons.append("promoted_followup")
    if isinstance(order["flags"], dict):
        card_handed = seen.get("flag_new")
        card_handed = card_handed if isinstance(card_handed, list) else []
        for flag in order["flags"].get("open", []):
            flag["key"] = "{} {} {}".format(flag["repo"], flag["sha"], flag["raised_at"])
            flag["new"] = flag["card_kind"] == "new" and flag["key"] not in card_handed
        if any(f["new"] for f in order["flags"].get("open", [])):
            reasons.append("flag_new")
        queued_seen = seen.get("promotion_queued")
        queued_seen = [key for key in queued_seen if isinstance(key, str)] if isinstance(queued_seen, list) else []
        for entry in order["flags"].get("queued", []):
            entry["key"] = "{} {}".format(entry["repo"], entry["sha"])
            try:
                waited = now - parse_time(str(entry.get("waiting_since") or ""))
            except ValueError:
                waited = None
            entry["new"] = waited is not None and waited > QUEUED_STUCK and entry["key"] not in queued_seen
        if any(entry["new"] for entry in order["flags"].get("queued", [])):
            reasons.append("promotion_queued")
        if write_state and holds_direction(state_dir) and any(
                f.get("card_kind") in ("new", "replacement") for f in order["flags"].get("open", [])):
            push_cards(state_dir, now, directives_file, order["flags"].get("open", []), errors)
    order["hygiene_answered"] = hygiene_answered(gh, seen, errors)
    if any(b["new"] for b in order["hygiene_answered"].get("batches", [])):
        reasons.append("hygiene_answered")
    order["hygiene_pass"] = dict(skipped) if low else hygiene_pass(gh, errors)
    order["awaiting_ci"] = awaiting_ci(slots_command, gh, host, seen, errors)
    if any(d["new"] for d in order["awaiting_ci"].get("done", [])):
        reasons.append("awaiting_ci_done")
    order["approval_cleared"] = approval_cleared(slots_command, host, seen, errors)
    if any(c["new"] for c in order["approval_cleared"].get("cleared", [])):
        reasons.append("approval_cleared")
    order["security_alerts"] = security_alerts(seen, errors, host, held=standing_order_holds(directives_file, now))
    if any(a["new"] for a in order["security_alerts"].get("alerts", [])):
        reasons.append("security_alert")
    order["worker_failed"] = worker_failed(slots_command, host, seen, errors, write_state=write_state, now=now)
    if any(f["new"] for f in order["worker_failed"].get("failed", [])):
        reasons.append("worker_failed")
    order["worker_idle"] = worker_idle(slots_command, host, seen, errors, now, None if low else gh)
    if any(i["new"] for i in order["worker_idle"].get("idle", [])):
        reasons.append("worker_idle")
    order["worker_stalled"] = worker_stalled(slots_command, host, seen, errors, now)
    if any(s["new"] for s in order["worker_stalled"].get("stalled", [])):
        reasons.append("worker_stalled")
    order["snoozed"] = snoozed(slots_command, gh, host, errors, now)
    order["ghost_assignments"] = dict(skipped) if low else ghost_assignments(rows, slots_command, gh, now, write_state, errors)
    if low:
        order["unflagged"] = dict(skipped)
        order["stale_flag"] = dict(skipped)
    else:
        promotable = unflagged(gh, order["flags"], seen, errors)
        if "error" in promotable:
            order["unflagged"] = {"error": promotable["error"]}
            order["stale_flag"] = {"error": promotable["error"]}
        else:
            order["unflagged"] = {"repos": promotable["repos"], "ahead_no_flag": promotable["ahead"]}
            order["stale_flag"] = {"repos": promotable["stale"]}
        if any(r["new"] for r in order["unflagged"].get("repos", [])):
            reasons.append("unflagged")
        if any(r["new"] for r in order["stale_flag"].get("repos", [])):
            reasons.append("stale_flag")
    order["overnight"] = overnight(state_dir, now, host, gh, seen, low, errors)
    if order["overnight"]["due"] and order["overnight"]["new"]:
        reasons.append("overnight")
    if host == "homelab":
        order["t3_link"] = {"skipped": "homelab"}
    else:
        order["t3_link"] = t3_link(os.environ.get("TICK_PREP_T3"), now, errors)
        problem = order["t3_link"].get("problem")
        if problem and problem != seen.get("t3_link"):
            reasons.append("t3_link")
    # The hygiene child belongs to whichever thread holds direction, on either host (example_conf#1355).
    order["hygiene_due"] = holds_direction(state_dir) and hygiene_due(state_dir, now)
    if order["hygiene_due"]:
        try:
            woke = parse_time(str(seen.get("hygiene_woke_at")))
        except ValueError:
            woke = None
        if woke is None or now - woke >= HYGIENE_REWAKE:
            reasons.append("hygiene_due")

    order["needs_model"] = bool(reasons)
    order["reasons"] = reasons
    order["errors"] = errors
    if write_state:
        try:
            record_ledger(state_dir, "tick-prep", now, order["rate_limit"])
        except OSError as exc:
            errors.append("gh-quota.log: {}".format(exc))
    return order


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--state-dir", default=os.environ.get("LOOP_WAKE_STATE_DIR") or str(Path.home() / ".argus" / "loop-wake"))
    parser.add_argument("--now", help="ISO date-time; default the current time")
    parser.add_argument("--out", help="write the work order here (mode 600) instead of stdout")
    parser.add_argument("--directives", help="a saved directives_read result: it gates the trunk_health step, which checks every active repo")
    parser.add_argument("--host", choices=("wsl2", "homelab"), default=os.environ.get("LOOP_WAKE_HOST") or "wsl2",
                        help="the T3 link step belongs to the WSL2 primary; hygiene follows the direction lease")
    parser.add_argument("--no-state", action="store_true", help="do not write the join-time cache or flags.last (a dry run)")
    args = parser.parse_args(argv)
    try:
        now = parse_time(args.now) if args.now else datetime.now(timezone.utc)
    except ValueError:
        print("--now must be an ISO date-time", file=sys.stderr)
        return 64
    apply_loop_token()
    mark_http_log()
    order = build(Path(args.state_dir), now, args.directives, not args.no_state, args.host)
    text = json.dumps(order, indent=1) + "\n"
    if args.out:
        write_private(args.out, text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
