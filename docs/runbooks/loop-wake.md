---
title: Server-decided orchestrator ticks with loop-wake on HSTB and exhosta
date: 2026-10-22
status: approved
approved: true
tags: [runbook, loop-state, afk-loop, aquila, exhosta, hstb, systemd]
---

# Runbook: loop-wake

Tracking issues: client and charters [deanjstone/example_conf#778](https://github.com/deanjstone/example_conf/issues/778),
server [deanjstone/argus#831](https://github.com/deanjstone/argus/issues/831), owner
steps [deanjstone/example_conf#779](https://github.com/deanjstone/example_conf/issues/779).
The owner approved the design on 2026-10-22.

**Not applied.** Nothing here is enabled. The timers carry `# argus-install: owner-enables`,
so `install-wsl2.sh` and `install-homelab.sh` link them and never enable them. Check with
`systemctl --user is-enabled loop-wake@direction.timer` before
trusting this paragraph.

## What it does

Before this change, four T3 schedules (`Aquila tick` and `AFK tick` on HSTB, and the two
exhosta standby ticks) started a model turn every 30 min, and most of those turns found
nothing to do. Now `hooks/loop-wake.sh direction` runs from a systemd timer and makes no
decision itself. The orchestrator is one thread holding both the `direction` and `afk`
roles (example_conf#798, #801), so the one run asks about both:

1. It gathers the gate inputs once, without a model: the locked sync of
   `~/repos/agent-loop` to `origin/deploy` (`scripts/sync-deploy-copy.sh`, example_conf#1133), the
   directives `version` (one `directives_read` of loop-state's record, example_conf#1154: `hooks/directives_effective.py`
   POSTs the tool call to `/mcp` with the afk token, the same URL and token directory as `/wake/check`; no file holds
   the directives, and a run fails when loop-state does not answer or holds none), `budget-signals --cwd <workspace>` (the
   direction workspace), the `needs:owner` listing (`backlog-labels.py needs-owner`, per repo
   over REST: the search index returned partial sets, example_conf#794), the line count of
   `backlog-labels.py queue --takeable` and the line count of the same listing with
   `--label efficiency:orchestrator` (`takeable_exempt`, argus#1171: the budget-exempt label,
   which `takeable` cannot tell apart; example_conf#1270).
2. It posts them to loop-state's `POST /wake/check` twice: for `direction` with the token in
   `~/.argus/loop-state/direction.token`, then for `afk` with `afk.token`. Both bodies carry
   `thread_id` from `direction.thread`. Only the `afk` body carries `takeable`, and `takeable_exempt` when it is
   above 0 (loop-state then wakes at `no_new_slots` for the exempt slot). Each token goes in
   a mode-600 header file, never on a command line, and is never printed. A loop-state that
   predates a field (the weekly figures, `reserve_percent`, `takeable_exempt`) refuses it with a 400; the run then
   posts that role again without it. While a live `ignore_weekly_budget` override is in the directives, the weekly
   figures are in neither body nor the saved files, and `scripts/tick-read.sh` leaves them out of `tick_gate`
   (example_conf#1573). With a `budget_lift_scope` override beside it the lift is scoped: `tick-read.sh` still
   reads `budget_rung` as if the lift were absent and reports the scope, and the queue is read with
   `--within-lift-scope` (example_conf#1772, `docs/reference/tick-charter/scoped-budget-lift.md`).
   `tick-read.sh --thread-id <id>` also prints `tick_gate_json`, each role's `tick_gate` arguments as one JSON
   text with the thread id first, so the tick copies it whole and retypes no field: a retyped `weekly_resets_at`
   (`2026-11-24T21:00`, a day early) reached 10 of 123 gate calls on 24 Nov 2026 (example_conf#1683).
3. It saves each role's posted inputs and answer to `~/.argus/loop-wake/direction.json` and
   `afk.json`. A woken tick reads both and starts at `tick_gate` instead of re-running the
   gather. Both files also carry `weekly_resets_at_local`, the reset in Sydney time
   (`Thu 26 Nov 2026, 07:59 AEDT`), saved only and never posted; `tick-read.sh` prints it as
   `weekly_resets_local`, so a tick quotes a finished string and never converts the UTC value
   (example_conf#1589). `afk.json` also carries `slot_cap` and `host_caps`; `direction.json` carries
   `context_tokens`, the direction thread's context from `budget-signals`.
3a. **Compaction** (example_conf#1262), every run, wake or not. When `context_tokens` is at or over
   `LOOP_WAKE_COMPACT_AT` (250000), `t3 thread show` reports no active run on the thread, and
   `~/.argus/loop-wake/direction.compact` (the epoch second of the last send) is absent or
   older than `LOOP_WAKE_COMPACT_COOLDOWN` (1800 s), it runs `t3 thread send <thread> /compact`,
   writes the file and logs `sent /compact to <thread> at <n> context tokens` (also a
   `compact sent` line in `events.log`). It runs before the tick prompt, so a woken tick finds
   the compacted thread. A thread with a turn active gets nothing this run and is checked again
   at the next. **Not in webhook mode** (step 4a): a webhook tick is a fresh session each run, so
   there is nothing to compact and this step is skipped. The charter's own 250k rule (tick step 22) is the fallback, because it only runs
   inside a tick: none ran from 22:17 to 07:35 AEDT on 8-9 Nov 2026 and context reached 455k.
   A failed `thread show` or `/compact` send does not stop the tick; it is pushed once like any
   other failure and the run exits 1.
   No `/compact` goes out in three cases (example_conf#1279, from the exhosta standby `e28ca4eb`
   being sent three on one unchanged 836,709 on 9 Nov 2026): the thread holds no lease (both
   answers quiet with `primary_alive` or `not_holder`; a wake answer such as `failover`,
   `standby_cadence` or `drain` is not that); the transcript's last compaction has no request
   after it (`compaction.floor_tokens` null, so the figure is from before it); or the figure's
   own `context_at` is not newer than the last send in `direction.compact`. A non-holder is also
   not ticked for a work order that needs the model, and the order's `wave-check.since` and seen
   records stay as they were for the holder's tick. The standby's own ticks that day were `drain`
   wakes (a exhosta worker was running), which stay.
4. If either answer is `wake: true`, it runs `t3 thread send <thread> "<tick prompt>"` once. The
   thread is the one in `~/.argus/loop-wake/direction.thread`: the lease holder on HSTB, the
   standby on exhosta. It keeps its file current in the charter's "confirm your wake" step. The
   merged tick runs both roles' `status_tick`, which answers both acknowledgement clocks.
   **No tick behind a tick** (example_conf#1394). The send writes its epoch second to
   `~/.argus/loop-wake/direction.tick` and logs `tick sent` in `events.log`. While that record is
   under `LOOP_WAKE_TICK_PENDING_MAX` (7200 s) old and `t3 thread show` reports a turn active, a
   tick is waiting or running, so a run that would wake asks loop-state and refreshes both role
   files as usual but runs no tick-prep, sends nothing and logs `tick skipped: one queued`
   (journal and `events.log`). `work-order.json`, `wave-check.since` and the seen records stay put
   for that tick. A thread seen idle clears the record, and a thread `t3` cannot read does not
   hold the tick back. Before this, a thread that could not drain (long turns, quiet window)
   collected one tick per poll: about 30 by 06:00 AEDT on 15 Nov 2026, and two back to back at
   08:50 and 08:51 AEDT after the example_conf#1366 fix.
4a. **Webhook mode** (example_conf#1537, decided in [example_conf#1426](https://github.com/acme-org/example_conf/issues/1426)).
   When `~/.argus/loop-wake/tick-webhook.url` exists and holds a URL (mode 600; `/report-to-aquila` reads the
   same file), a wake POSTs that URL in place of the `t3 thread send` of the tick prompt, and the `/compact`
   send of step 3a does not run: each webhook run is a fresh session. The body is JSON,
   `{"source": "loop-wake", "host": "<host>", "reason": "<the wake reasons>"}`. The URL is the webhook's
   only auth. It is read inside the call into a mode-600 curl config file, so it is on no command line,
   and curl's own error text is dropped; the run logs only `webhook posted http=<code>` (journal) and
   `tick sent webhook (<reasons>)` (`events.log`). A non-2xx answer or an unreachable webhook fails the run
   like a failed send (pushed once, no tick record written, exit 1); the failure line carries the code, never
   the URL. The no-tick-behind-a-tick record of step 4 works as before, against the thread in `direction.thread`.
   **With no file, or a blank one, nothing changes**: the send and the `/compact` run exactly as in steps 3a and 4.
   `--dry-run` says which mode it would use and prints neither the URL nor any POST.
   **A webhook wake is checked by its effect** ([example_conf/1639](https://github.com/acme-org/example_conf/issues/1639)).
   A 2xx means the relay accepted the POST, nothing more. At 09:32:21 AEDT on 23 Nov 2026 exhosta got `http=202` for a
   `failover` wake, and its T3 server restarted for an update at 09:32:22: the relay found the origin down
   (`connection refused` on `127.0.0.1:3773` in `~/.t3/userdata/logs/boot-service.log`), dropped the delivery, and no standby
   run followed. The thread was not the cause: it was settled and still received later webhooks. The run now reads
   `runCount` from `t3 thread show --messages 0 --json` before the POST and waits `LOOP_WAKE_ANSWER_WAIT` (90 s,
   polling every `LOOP_WAKE_ANSWER_POLL`, 5 s) for it to rise. No rise: `events.log` gets `webhook re-posted`, the
   webhook is POSTed once more and awaited again. No rise again: `events.log` gets `wake_unanswered (<reasons>)`,
   `direction.tick` and `tick-queued` are removed so the next poll posts again, and one brrr push goes out per incident
   (title `Aquila wake unanswered`, level `active`, both hosts; `wake-unanswered.alerted` holds the incident until a
   webhook is answered, which logs `wake_unanswered cleared`). A thread that cannot be read before the POST is not
   checked. Tests: `tests/loop_wake_answered.bats`.
   **A failover does not stand while the primary answers** ([example_conf/1640](https://github.com/acme-org/example_conf/issues/1640)).
   HSTB booted at 09:27 AEDT on 23 Nov 2026 and ticked at 09:30-09:36; exhosta's failover wake went out at 09:32,
   because loop-state counts missed ticks and the last one was old. On exhosta, a `failover` answer is now checked once
   per run with `tailscale ping --c 1 --timeout 5s <primary>` (private value `EXAMPLE_REPO_TAILNET_HOST_HSTB`). A pong
   makes the saved role files read `wake: false`, `reason: primary_alive`, `vetoed_failover: true`, logs `failover vetoed`
   and wakes nothing. The veto lasts `LOOP_WAKE_FAILOVER_VETO_MAX` (7200 s) from the first one
   (`failover-veto.since`, removed by any run with no failover answer); after that `failover veto expired` is logged and
   the failover stands. A name that is not set or no tailscale lets the failover stand as before.
   **No-failover order and stalled-HSTB alert** ([config/2179](https://github.com/acme-org/config/issues/2179)).
   On exhosta, `loop-wake.sh` checks the directives via `hooks/directives_effective.py` (`exhosta_failover_barred`): a
   HSTB-only / no-failover order in `ordering` or live `standing_orders` bars exhosta failover unless a live
   `allow_lease_failover: true` override opts in, and any failure to read or check directives fails closed. While
   exhosta failover is barred, a `failover` answer never wakes a exhosta tick or posts the tick webhook: the saved role
   files record `wake: false`, `reason: failover_barred`, `failover_barred: true` (non-holder) and `failover barred` is
   logged. When the veto expires while the primary still answers pings and exhosta is barred, the run alerts the exhosta
   owner chat once per incident (`[tick-report]` `CRITICAL:` via `t3 thread send` to `owner_threads.exhosta` from
   `lease_read`, else `<state>/owner.thread`; falling back to `LOOP_WAKE_NOTIFY_CMD` or `brrr-notify` title
   `HSTB tick stalled`, level `active`), tracked in `primary-stalled.alerted` until a run has no failover answer. Tests:
   `tests/loop_wake_failover_veto.bats`, `tests/test_directives_effective.py`.
   **A failed ping is held, not trusted** ([example_conf/1856](https://github.com/acme-org/example_conf/issues/1856)).
   On 29 Nov 2026 at 22:53 UTC (09:53 AEDT on 30 Nov) the wake went out 18 s before the HSTB tailnet node answered
   after HSTC's boot, so a failed ping stood as a failover against a primary that was booting. The first failed ping
   now records `failover-unreachable.since` and holds the failover (`wake: false`, `reason: failover_unconfirmed`,
   logs `failover held`, no tick). It stands only once `LOOP_WAKE_FAILOVER_GRACE` (1200 s) have passed with no pong,
   so a primary that stays off still fails over, about 20 minutes late. A pong clears the record. Owner step: put the
   primary's tailnet name in BWS as `EXAMPLE_REPO_TAILNET_HOST_HSTB`, then `bash scripts/private-value.sh --sync` on
   exhosta. Tests: `tests/loop_wake_failover_veto.bats`.
5. On any failure (the fetch, `gh`, loop-state, `t3`, or a missing token or thread file), it
   pushes once, wakes nothing and exits 1. The push goes over the Telegram heartbeat on
   exhosta and brrr on HSTB. Nothing more is pushed until a run succeeds; the failure is
   kept in `~/.argus/loop-wake/direction.failing`. One exception: if one role's post fails and
   the other answered `wake: true`, the tick is still sent (that role's 10 min clock is already
   running), then the failure is pushed and the run exits 1.

Any argument other than `direction` is a usage error (exit 64). There is no `afk` run, no `afk`
timer and no `merged` marker file: the script has one shape. A `~/.argus/loop-wake/merged` file
left over from the cutover (example_conf#799, #800) is ignored and can be deleted.

| Host | Timer | Cadence |
|---|---|---|
| HSTB | `loop-wake@direction.timer` | `*:05/10` (every 10 min) |
| exhosta | `loop-wake@direction.timer` | `*:00/10` (every 10 min) |
| HSTB | `tick-ci-watch.timer` (CI watch) | `*:0/2` (every 2 min) |

**CI watch** (example_conf#1588; the owner decision, 21 Nov 2026). Between full
polls, `tick-ci-watch.timer` runs `hooks/ci-watch.py direction`: it reads the `awaiting_ci` slots
with tick-prep's own step and, only when a slot's CI has newly finished, starts
`loop-wake@direction.service`, so a green or red slot reaches the tick within about 2 minutes instead
of up to 30. No slot awaiting CI costs one loop-state read and no GitHub call. It does nothing
unless `loop-wake@direction.timer` is enabled, and won't start the poll twice for the same slot
within 10 minutes (`ci-watch.last`). Both units set `TICK_PREP_SLOT_HOSTS=hstb,exhosta`, since the
HSTB lease holder launches exhosta slots too. Logs: `journalctl --user -u tick-ci-watch.service`.
Set `CI_WATCH_DEBUG=1` on the service (`systemctl --user edit tick-ci-watch.service`) to log each slot
it read, its host, `ci_ref` and verdict, or why it skipped it (example_conf#1613). A `0 slot(s) still
waiting` line is true when none awaits CI; `(N finished, already handed to a tick)` means they did finish.
**Dead workers** (example_conf#1655). The same run also reads each running slot's worker thread
(`hooks/t3-thread-failed.py`, in the T3 state of the host that holds the slot: local for HSTB slots,
ssh for exhosta). A thread whose latest turn failed (an OOM kill leaves "Killed: out of memory.") starts
`loop-wake@direction.service` once, the order gets `worker_failed` and an `errors` line
`worker <thread> failed: <error>`, and the tick settles the slot (charter step 12, Failed worker). A
host that does not answer ssh is an `errors` line (`worker_failed: exhosta: ...`), never a failed worker.
A running worker idle over 10 minutes (example_conf#1910: a resume sends the worker nothing, so a worker that had
already ended its turn sat idle for 36 minutes) starts the same wake: `worker_idle` lists it with its
`last_turn_end` and `idle_minutes`, and `wake.seen` `worker_idle` keeps each `<issue> <thread> <last-turn-end>`
key once. Its test is `tests/tick_prep.bats` (`worker_idle:`) and `tests/ci_watch.bats`.
**An idle worker with finished work is raised again** (config#2474). On 17 Dec 2026 a worker whose PR had merged
and another whose blocker had closed sat on `new: false` rows for over an hour. A row whose PR merged since the slot
started, or whose native blockers are all closed with one closed after the worker's last turn, carries `actionable`
(`pr_merged`, `blocker_closed`) and a key with a 30-minute bucket, so it wakes again each bucket until the slot is
closed or the worker takes a turn. `tick-read.sh` prints `work_order.open_items` and `quiet_exit`: a row handed to an
earlier tick still counts, so such a tick is never quiet. A flag raised after the repo's earlier card was withdrawn
has `card_kind` `new` and wakes once through `wake.seen` `flag_new`; a SHA that replaces a standing card is a
`replacement` and wakes nothing.
Finished slots that sit unresumed are usually not the watch: check `events.log` for `tick skipped: one
queued`. At most one tick is queued or running (example_conf#1569), so a wake during a long tick is merged and
read when that tick ends. On 22 Nov 2026 the watch started loop-wake 1 to 2.5 minutes after CI finished on
all three slots (example_conf#1613); the ~55 minutes were a running tick.

The server decides the answer (see the `/wake/check` table in argus
`apps/loop-state-mcp/README.md`). A quiet poll on the primary is recorded as a tick
marked `recorded_by: client`. Every `wake: true` must be answered by a model tick within
10 min, or liveness reads `stalled` and the standby may fail over.

## Before enabling

1. loop-state is deployed with schema version 5 and answers `/wake/check` (#779 step 1,
   with the deploy commands in argus#833).
2. Both hosts have both role tokens: `ls -l ~/.argus/loop-state/afk.token ~/.argus/loop-state/direction.token`
   (written by `bash ~/repos/agent-loop/scripts/loop-state-client-token.sh`).
3. Each host has its thread files, holding the thread that should be woken there:
   ```bash
   mkdir -p ~/.argus/loop-wake
   printf '%s\n' '<direction thread id on this host>' > ~/.argus/loop-wake/direction.thread
   ```
   On HSTB that is the thread holding the leases (`lease_read`). On exhosta it is the standby
   thread. After rotation (#779 step 6), the amended thread rewrites its own file.
4. The deploy copy is current and the units are linked:
   ```bash
   git -C ~/repos/agent-loop fetch origin deploy && git -C ~/repos/agent-loop switch --detach origin/deploy
   bash ~/repos/agent-loop/scripts/install-wsl2.sh      # on HSTB
   bash ~/repos/agent-loop/scripts/install-homelab.sh   # on exhosta
   ```

## Dry run

```bash
~/repos/agent-loop/hooks/loop-wake.sh direction --dry-run
```

It prints both bodies it would post, the context size against the compaction threshold and the thread it would wake. **It posts nothing**: a
`wake: true` answer starts the 10 min acknowledgement clock, and a dry run sends no tick to
answer it, so the primary would read as stalled. It does not update the deploy copy,
send, push or write state.

To see a real answer without side effects, use the exhosta probe from argus#833, here with the token kept off curl's command line (`printf` is a shell builtin). A standby
that gets `primary_alive` records nothing:

```bash
curl -fsS -X POST http://127.0.0.1:3791/wake/check \
  -H @<(printf 'Authorization: Bearer %s\n' "$(cat ~/.argus/loop-state/afk.token)") -H 'Content-Type: application/json' \
  -d '{"role":"afk","host":"exhosta","thread_id":"probe","directives_version":"x","needs_owner":[],"takeable":0}'
# expect {"wake":false,"reason":"primary_alive","recorded":false} while the HSTB AFK thread is alive
```

## Enabling

On each host, after disabling that host's T3 tick schedules (`Aquila tick` and `AFK tick` on
HSTB, the standby ticks on exhosta):

```bash
systemctl --user enable --now loop-wake@direction.timer
```

## Verifying

```bash
systemctl --user list-timers 'loop-wake@*'
journalctl --user -u 'loop-wake@*' --since '1 hour ago' --no-pager
cat ~/.argus/loop-wake/direction.json ~/.argus/loop-wake/afk.json
ls ~/.argus/loop-wake/*.failing 2>/dev/null || echo "no failure outstanding"
```

After promotion, check the compaction path once: `grep 'sent /compact' ` in the journal, or `cat ~/.argus/loop-wake/direction.compact`
(epoch seconds) and the thread's "Context compacted" line in T3.

Each run logs one line: `no wake: <reasons>`, `woke <thread>: <reasons>` (one `<role>: <reason>` per role), or the failure.
`status_read` reports model and client-recorded ticks separately (`ticks`), plus the
holder's `wake` with any unanswered `pending_since` / `ack_due_at`. A woken thread should
answer within 10 min. A `pending_since` older than that means the tick did not arrive.

## Tick webhook (example_conf#1537)

Owner step, not done by the script: create the tick `schedule_task` (webhook, `Aquila` project, `freshSession: true`; the thread it starts is `Ops Manager`, and there is no `Aquila Tick` project since [example_conf#1814](https://github.com/acme-org/example_conf/issues/1814)),
then write its URL to `~/.argus/loop-wake/tick-webhook.url` with mode 600, read from the clipboard or a
secret prompt, never pasted into a command line or a chat. The next run uses it. To go back to the thread
send, delete the file. Check the mode with `stat -c '%a' ~/.argus/loop-wake/tick-webhook.url` (expect `600`)
and the effect with `grep 'webhook posted' ` in the journal after a wake. Restarting the tick in a new thread on the same host needs a new schedule and URL, because each schedule owns its thread (`freshSession: true`, bound to no thread): make it with this owner step, open the thread its first run starts and run `/aquila-handover rotate the tick` there. It deletes the old schedule with your yes and moves the leases; it rebinds nothing (example_conf#1813, example_conf#1859). No tick or agent creates the schedule, since `schedule_task` prints the URL on creation; only this owner step does. The cutover is
[example_conf#1539](https://github.com/acme-org/example_conf/issues/1539).

## Overnight review wake (example_conf#1510)

Once a day tick-prep's `overnight` step wakes the tick for the overnight outputs, through the same path as every
other work-order reason. From 04:00 AEDT or AEST (Sydney), when the exhosta `session-tasks` run has written its
`=== heartbeat (` block to `~/.argus/session-tasks-daily-logs/<date>.log`, the order's `overnight` entry is due and
`new`, the reason `overnight` sets `needs_model`, and `loop-wake` records `overnight <date>` in `wake.seen` (`overnight`)
with the pass time (`overnight_at`) once the order has gone out. A day wakes once whatever the poll cadence.

- **Parts:** `heartbeat` (the ❌/⚠️ lines and the run-log path), `consolidation` (the open `memory-consolidation` PR in
  `deanjstone/context`: number and open findings), `briefing_flags` (`ops` rows with `section: "flagged"` from today's
  briefing), `stars` and
  `captures` (new since `overnight_at`, else 24 hours). A part with an `error` is the tick's to do by hand.
- **No heartbeat:** the step waits quietly until 09:00, then wakes with `heartbeat.error`; from 12:00 it leaves a day with
  none to the run's failure notifier (`session-tasks-failed.service`).
- **Reads:** exhosta reads the run log from disk; HSTB reads it over `ssh exhosta` (`TICK_PREP_SSH_EXHOSTA`).
- **Lease:** only the thread holding `direction` runs the step: tick-prep reads the answer `loop-wake` saved in
  `direction.json` (a `primary_alive` or `not_holder` answer is `{skipped: not_holder}`), the same answer that decides
  whether `loop-wake` sends a tick at all. With HSTC off at 04:00 exhosta's tick holds the lease after failover and
  does the review; HSTB's tick does not run it.
- **Shared record:** `wake.seen` is per host, so the date is also kept in `~/.argus/loop-wake/overnight.seen` **on
  exhosta**, one `overnight <date>` line per day (`hooks/overnight_seen.py`). `loop-wake` appends the key there after the
  order goes out (HSTB over ssh); tick-prep reads it when the day is about to wake the tick, so a date exhosta's tick reviewed is
  not reviewed again when HSTB comes back and reclaims the lease. A shared record that cannot be read (exhosta
  unreachable from HSTB) waits quietly like a missing run log, and wakes with the heartbeat part in error from 09:00.
- **Check by hand:** `python3 hooks/tick-prep.py --no-state --out /dev/stdout | jq .overnight`. To re-wake a day, delete
  its `overnight <date>` entry from `~/.argus/loop-wake/wake.seen` and the line from exhosta's `~/.argus/loop-wake/overnight.seen`.
- **Not here:** the review itself (consolidation decisions, research issues, the 22:00 to 07:00 owner-chat rule) is the
  tick charter's, [example_conf/1509](https://github.com/deanjstone/example_conf/issues/1509).

## Stopping

```bash
systemctl --user disable --now loop-wake@direction.timer
```

While stopped, nothing wakes the threads on that host. To go back to T3 schedules, re-enable
the T3 tick schedules and rotate onto the earlier charters. That is a roll-forward by PR,
as for any charter change.

## Failover test (#779 step 5)

1. On HSTB: `systemctl --user stop loop-wake@direction.timer`.
2. Wait about 70 min, long enough for 2 missed ticks. `status_read` shows the HSTB holder `stalled`.
3. On exhosta: `journalctl --user -u 'loop-wake@*' --since '15 min ago' --no-pager` shows
   `woke <standby thread>: failover`. `lease_read` names the standby after it runs `lease_failover`.
4. On HSTB: `systemctl --user start loop-wake@direction.timer`. The next poll
   answers `reclaim`, the primary runs `lease_reclaim`, and `lease_read` names it again.
5. exhosta drains: the AFK standby is woken with `drain` while its `host: exhosta` slots are
   open, and with `primary_alive` once they are gone. A `drain` wake stays unanswered by
   design (the standby never ticks without the lease); only a holder's unanswered wake
   reads as stalled.

## Settings

The units set `LOOP_WAKE_HOST`. The rest default sensibly and are listed in the script
header: `LOOP_WAKE_URL` (`https://<exhosta tailnet name>:3791`, the name from `EXAMPLE_REPO_TAILNET_HOST_EXHOSTA`), `LOOP_WAKE_REPO`,
`LOOP_WAKE_STATE_DIR`, `LOOP_WAKE_TOKEN_DIR`, `LOOP_WAKE_LOCK`, `LOOP_WAKE_T3_BIN`,
`LOOP_WAKE_NOTIFY_CMD`, `LOOP_WAKE_COMPACT_AT` (250000) and `LOOP_WAKE_COMPACT_COOLDOWN` (1800).

## Usage endpoint 401 and 429

`budget-signals` reads the claude.ai usage endpoint with the OAuth token in `~/.claude/.credentials.json` (example_conf#1465). It never refreshes that token: a Claude Code session on the host does, and rotating the refresh token from a poll could log that session out.

- **What happened on exhosta, 18 to 19 Nov 2026:** a 401 (the token past its `expiresAt`), then 429 on every 10-minute poll, then a good read about 1.5 hours later with no action taken. The exhosta logs were not readable from the worker thread, so the 401-to-429 link is the issue's reading of the sequence, not proven; the script's side is: it had no cache and no backoff, so every poll hit the endpoint and the loop saw `unknown`.
- **Now:** after a good read the reply is saved in `~/.local/state/budget-signals/usage.json` (mode 600, no token). A failed read keeps that reading when it is under 6 hours old and its own window has not reset: `usage_stale` is `true`, `usage_age_seconds` says how old, and the `window:` line in `errors` carries the cause and the age. After an HTTP error the endpoint is not asked again until the reply's `Retry-After`, else 15 minutes doubling to 1 hour. A token already past `expiresAt` is never sent.
- **When it stays `unknown`:** no good read in the last 6 hours, or the window has reset. Owner step: open `claude` once on that host (any prompt), which refreshes the token, then re-run `budget-signals`. Delete the state file to drop a backoff early.
