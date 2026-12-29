#!/usr/bin/env bash
# Ask loop-state whether this tick needs a model turn, and wake the orchestrator
# thread only when it does (example_conf#778; server side argus#831). Run by
# loop-wake@direction.timer on HSTB and exhosta (both every 10 min). It
# holds no decision logic: POST /wake/check decides.
#
#   loop-wake.sh direction [--dry-run]
#
# The orchestrator is one thread holding both the direction and afk roles
# (example_conf#801, shape chosen in #798, trimmed to it in #1046). The run asks
# about BOTH roles, each with its own token, both for the thread in
# <state>/direction.thread, writes both roles' inputs and sends one tick prompt if
# either answers wake: true.
#
# One run:
#   1. Gather the gate inputs without a model, as tick step 1 does, once for both
#      roles: the locked sync of the deploy copy to origin/deploy (scripts/sync-deploy-copy.sh), the
#      directives `version` (read from loop-state's directives record, below), budget-signals for the direction workspace, the
#      needs:owner listing and the count of `backlog-labels.py queue --takeable`.
#   2. POST them to /wake/check with each role's token from ~/.argus/loop-state/,
#      once per role (direction, then afk). The token only ever sits in a mode-600
#      header file, never on a command line.
#   3. Save each role's posted inputs and answer to <state>/<role>.json, which a
#      woken tick reads instead of re-running step 1. The files also carry
#      `weekly_pace` and, for afk, `slot_cap`: the directives' `max_slots`.
#      `max_slots` and `host_caps` are the effective ones: a live `overrides` entry from
#      the directives applies while now < its `until` (hooks/directives_effective.py,
#      example_conf#1096).
#      The directives are loop-state's record (argus#1067, example_conf#1154): one
#      `directives_read` per run, through hooks/directives_effective.py, which POSTs the
#      tool call to loop-state's /mcp with the afk token (the same URL and token
#      directory as /wake/check). No file holds them, and the run fails when loop-state
#      does not answer or holds none: it never reads an older copy.
#      A loop-state that predates argus#862 refuses the weekly fields with a 400; the
#      run then posts again without them. A live `ignore_weekly_budget` override in the
#      directives leaves the weekly fields (and `weekly_pace`) out of the bodies and the
#      saved files altogether (example_conf#1573).
#      The directives' `reserve_percent` rides in the body when set (example_conf#871);
#      a loop-state that predates it refuses it the same way and is posted again without.
#   4. Either role wake: true → `t3 thread send <thread> "<tick prompt>"`, once, where
#      the thread is <state>/direction.thread: the holder on HSTB, this host's
#      standby on exhosta. The thread keeps that file current (its charter's
#      "confirm your wake" step). Both roles wake: false → exit 0.
#      No tick is queued behind a tick (example_conf#1394). The send records its epoch second in
#      <state>/direction.tick. While that record is under LOOP_WAKE_TICK_PENDING_MAX (2 h) old and
#      `t3 thread show` still reports a turn active, and the messages read show a tick prompt in the active
#      run or a later one, a tick is waiting or running (an owner turn or a nudge running alone is no
#      tick: example_conf#1567, the tick has run and the next one is sent, queued behind it): the run still asks
#      loop-state and refreshes both role files, but sends no tick, still runs tick-prep and saves the work order (below), and logs
#      `tick skipped: one queued` in events.log. A thread seen idle clears the record; a thread that
#      cannot be read is not held back. Every send is logged as `tick sent` in events.log.
#      At most one tick is active or queued (example_conf#1569). hooks/tick-wake-state.sh keeps three
#      markers beside direction.tick: tick-queued (set by every send or webhook post, here and in
#      hooks/tick-webhook-post.sh; cleared when scripts/tick-read.sh starts the tick), tick-running (set
#      and cleared by tick-read.sh) and tick-wake.merged (one line per wake skipped for a queued or
#      running tick). Either marker holds a tick back like the record above, so a webhook tick, which never
#      shows in the thread, is held back too. A skipped wake is merged, not dropped: the tick re-reads at its
#      start, or runs the checklist again at its end (`tick-read.sh --end`). Tick-prep runs and saves the
#      work order on every poll, skipped tick or not, so the order a tick reads is never older than a poll.
#      The tick webhook (example_conf#1537, decided in #1426): with <state>/tick-webhook.url present
#      and non-blank, a wake POSTs that URL in place of the `t3 thread send` of the tick prompt. The
#      body is JSON, {"source": "loop-wake", "host": ..., "reason": ...}. Each webhook run is a fresh
#      session, so step 4a's `/compact` send does not run either. The URL is the webhook's only
#      auth: it is read inside the call into a mode-600 curl config file (never a command line) and
#      the run logs only `webhook posted http=<code>`. A non-2xx answer or an unreachable webhook
#      fails the run like a failed send. With no file, nothing changes: the send and `/compact` both run.
#      A webhook wake is checked by its effect (example_conf#1639). The webhook's 2xx is the relay accepting the
#      POST, not a run starting: at 09:32 AEDT on 23 Nov 2026 exhosta's T3 server restarted for an update 1 s after a
#      202, the relay found the origin down and the failover wake was lost. The run reads the thread's `runCount`
#      before the POST and polls (LOOP_WAKE_ANSWER_POLL, 5 s) for a higher one for LOOP_WAKE_ANSWER_WAIT (90 s).
#      None: it logs `webhook re-posted` and POSTs once more, then waits again. None again: it logs `wake_unanswered`,
#      removes the tick record and the queued marker (the next poll posts again) and pushes once per incident with
#      brrr-notify on either host (title `Aquila wake unanswered`, level `active`; <state>/wake-unanswered.alerted
#      holds the incident, an answered webhook logs `wake_unanswered cleared`). A thread whose count cannot be read
#      before the POST is not checked. The run still exits 0: the poll is not what failed.
#      A reclaim wake is never skipped for a queued tick (example_conf#1747): the primary taking the lease
#      back is sent (or posted) whatever is queued, and logs `reclaim wake ...: sent although a tick is queued`.
#   4-stuck. A queued or running tick that cannot move alerts (example_conf#1747). From 03:13 to 05:38 AEDT on 26 Nov 2026
#      the tick sat on an approval prompt raised by its own `gh api -X POST .../assignees` and five polls logged
#      `tick skipped: one queued` with nothing pushed. Whenever a tick is outstanding (queued, running, or recorded as
#      sent), on a quiet poll too, the run reads `t3 thread show` afresh: on a thread that is busy, a pending prompt
#      (`pendingRequestCount`) older than LOOP_WAKE_TICK_PROMPT_GRACE (120 s) since the thread's `updatedAt`, or no
#      activity for LOOP_WAKE_TICK_IDLE_MAX (900 s, 15 min), pushes once per incident with brrr-notify on either host
#      (title `Aquila tick stuck`, level `active`; <state>/tick-stuck.alerted holds the incident; events.log gets
#      `tick stuck alert sent`). The next run that finds the thread moving, idle or with no tick outstanding logs
#      `tick stuck cleared` and removes the marker. A thread that cannot be read, or reports no `updatedAt`, is
#      neither alerted on nor cleared. With LOOP_WAKE_NOTIFY_CMD set the alert goes to it as `<cmd> error <line>`.
#   4-standby. The exhosta standby's thread is found or made on demand (example_conf#1556, owner, 21 Nov 2026).
#      <state>/direction.thread may name a thread that was settled, archived or deleted since the last wake (the
#      standby 00000000 was settled at 07:43 AEDT on 21 Nov while the file still named it). When a role answers
#      wake: true with the reason failover or drain, on exhosta, with no webhook and no tick already queued, the
#      run asks envs/homelab/scripts/t3-open-thread.sh --keep-thread <that thread> --reuse for today's thread, titled
#      `Aquila 🏠 <D Mon>` (Sydney date, e.g. `Aquila 🏠 21 Nov`): a live named thread is kept; otherwise a thread of
#      the Aquila project (the `direction` workspace of envs/wsl2/charters.txt) with exactly that title is brought
#      back (unarchived, unsettled, unsnoozed as needed); only with none is one created. The chosen thread's id is
#      written to <state>/direction.thread and the tick goes to it. A created thread already carries the tick prompt
#      as its first message, so that run sends no second one. A quiet answer, any other wake reason, a dry run, HSTB
#      and a webhook run never look up, unsettle or create a thread. A helper that fails or prints something
#      unreadable is reported like any failure, and the tick still goes to the thread the file named.
#   4-veto. A failover answer does not stand while the primary answers (example_conf#1640, owner, 23 Nov 2026). HSTB
#      booted at 09:27 AEDT on 23 Nov 2026 and ticked at 09:30-09:36, and exhosta sent its failover wake at 09:32:
#      loop-state counts missed ticks, so it decided on the old tick time. On exhosta, a `wake: true` answer with the
#      reason `failover` is checked once per run with `tailscale ping --c 1 --timeout 5s <primary>` (the private value
#      EXAMPLE_REPO_TAILNET_HOST_HSTB, from the environment or ~/.argus/private/). A pong turns the answer into
#      `wake: false, reason: primary_alive, vetoed_failover: true` in the role's saved file and in this run, logs
#      `failover vetoed` (journal and events.log) and wakes nothing for it, so the standby never runs lease_failover
#      against a live primary. The veto holds for LOOP_WAKE_FAILOVER_VETO_MAX (7200 s) from the first one
#      (<state>/failover-veto.since, removed by any run with no failover answer); past it `failover veto expired`
#      is logged and the failover stands, so a primary that answers the network but runs no ticks is still failed
#      over from. No name set, no tailscale or a ping that fails: the failover stands as before (the first two are
#      logged). A drain wake is never pinged.
#      When directives bar exhosta failover (`directives_effective.py` `exhosta_failover_barred`, config#2179;
#      lifted only by a live `allow_lease_failover: true` override, and failing closed when directives cannot be
#      read or checked), a failover answer never wakes a exhosta tick: the saved role files read `wake: false,
#      reason: failover_barred, failover_barred: true` (non-holder) and `failover barred` is logged. When the
#      veto expires while the primary still answers pings and exhosta is barred, the run alerts the exhosta owner
#      chat once per incident (`[tick-report]` `CRITICAL:` via `t3 thread send` to `owner_threads.exhosta` from
#      `lease_read`, else `<state>/owner.thread`; falling back to `LOOP_WAKE_NOTIFY_CMD` or `brrr-notify` title
#      `HSTB tick stalled`, level `active`; `<state>/primary-stalled.alerted` holds the incident until a run has
#      no failover answer).
#   4a. Before that tick, and whether or not it wakes: compaction (example_conf#1262). With
#      budget-signals' `context_tokens` at or over LOOP_WAKE_COMPACT_AT (250k), the thread
#      with no active turn (`t3 thread show`), and no `/compact` sent in the last
#      LOOP_WAKE_COMPACT_COOLDOWN (30 min, <state>/direction.compact), it runs
#      `t3 thread send <thread> /compact` (T3 queues it behind any turn) and logs the send.
#      The charter's 250k rule stays as the fallback, but it only runs inside a tick, and
#      none ran from 22:17 to 07:35 AEDT on 8-9 Nov 2026 while context reached 455k.
#      `context_tokens` is also saved in direction.json. A failed read or send is reported
#      once like any other failure, after the tick has gone out.
#      Three cases send no `/compact` (example_conf#1279): the thread holds no lease (every
#      answer came back quiet with `primary_alive` or `not_holder`; a wake answer, such as
#      `failover`, `standby_cadence` or `drain`, keeps it a holder for this purpose); the
#      transcript's last compaction has no request after it; or the figure was read before the
#      last `/compact` this script sent (`context_at` from budget-signals, against <state>/direction.compact).
#      A non-holder is not ticked for a work order that needs the model either, and the order's
#      wave-check time and seen records stay put for the holder's tick.
#   4b. The afk check also carries `host_gates_ok` (example_conf#1261, loop-state side argus#1167):
#      the charter's Load, Memory and Disk gates and the host's Sydney quiet window (its host_gates
#      quiet_window, default 00:30-05:00), read
#      here from the host's `/proc` and `df` against `directives_effective.py --host <host>`. false
#      means a slot could not start now, so loop-state does not wake for a free slot. Each
#      blocking gate adds one line to afk.json's `errors` in the charter's wording, and a gate
#      that cannot be read adds a line saying so and does not block. A loop-state that predates
#      the field answers 400 and the run posts again without it.
#   4c. The routine tick work runs here, without a model (example_conf#1263, review #1258 R2):
#      hooks/tick-prep.py writes a work order (wave-check listing, map auto-close candidates, T3
#      update dry-run) saved as <state>/work-order.json beside the role files. A work order that
#      needs the model (a new issue to wave-check, a map to close) wakes the thread although
#      loop-state answered quiet, and the tick reads the order in place of repeating the steps.
#      <state>/wave-check.since moves to the order's `now` once the order has gone out, with the
#      wake or with nothing to hand over; a failed wake leaves it, so the next run lists the same
#      issues again. A tick-prep that fails or writes an unreadable order is reported once like
#      any failure, drops the stale order and never blocks a wake loop-state asked for. A deploy
#      copy without hooks/tick-prep.py (before the promotion that ships it) skips the step.
#      The order also carries `trunk_health` (example_conf#1275): scripts/trunk-health.sh for every
#      active repo (tick-prep gets the directives with --directives, and checks the owner's active repos; the
#      record's repo lists are not read since example_conf#1778, every repo is branch + PR), so a
#      woken tick does not run it. A repo that fails wakes the thread once: <state>/trunk-health.seen
#      holds each failing repo's HEALTH line once the order has gone out, and tick-prep wakes only for
#      a fail whose line is not there. A dry run passes --no-state, so it writes no state.
#      The order also carries the flag watch, the T3 link check and `hygiene_due` (example_conf#1276):
#      tick-prep reads the promotion flags, writes <state>/flags.last and runs `t3 environment list`,
#      and is told the host (--host) because the link step belongs to the HSTB primary; `hygiene_due` follows the direction
#      lease on either host, read from the last answer saved in <state>/direction.json (example_conf#1355). A
#      link problem or hygiene_due wakes the thread once: <state>/wake.seen holds the link problem the
#      last woken order carried and when a hygiene wake went out (a gated tick is woken again after 6
#      hours, not on every poll), written once the order has gone out like trunk-health.seen.
#      A hygiene wake also logs `hygiene due (last run <time>)` to events.log (example_conf#1445).
#      A promotion wakes the thread only through `promoted_followup` (example_conf#1351): a promoted flag
#      whose issue has an owner step waiting. wake.seen `promoted_followup` lists the `<repo> <sha>` keys
#      already handed over, so each flag wakes once.
#      A slot in awaiting_ci whose checks have finished wakes the thread too (example_conf#1379): tick-prep
#      reads the slots (directives_effective.py --slots awaiting_ci) and the checks on each `ci_ref`, and
#      puts the result in the order's `awaiting_ci`. wake.seen `awaiting_ci_done` lists the `<issue> <ci_ref>`
#      keys already handed over, so each slot and ref wakes once; the woken tick still applies step 13a.
#      A slot parked for a tool-approval prompt whose prompt has cleared wakes the thread too (example_conf#1516):
#      the order's `approval_cleared` lists each such slot, and wake.seen `approval_cleared` lists the
#      `<issue> <thread> <parked-at>` keys already handed over, so each park wakes once; the woken tick
#      un-parks it (charter step 12).
#      A running slot whose worker thread has failed wakes the thread too (example_conf#1655): a worker killed
#      by an OOM kill sends no wake, so its slot sat `running` until the next model tick. The order's
#      `worker_failed` lists each such slot, and wake.seen `worker_failed` lists the `<issue> <thread>
#      <failed-at>` keys already handed over, so each failure wakes once; the woken tick reads the error and
#      frees the slot (charter step 11, Failed worker). hooks/ci-watch.py starts this poll within 2 minutes.
#      A running slot whose worker has gone idle (its last turn ended over 10 minutes ago, no report, nothing
#      pending) wakes the thread the same way (example_conf#1910): a resume that moves a slot back to running
#      sends no message. The order's `worker_idle` lists each such slot and wake.seen `worker_idle` holds the
#      `<issue> <thread> <last-turn-end>` keys, so each idle stretch wakes once (charter step 13).
#      A new promotion card wakes the thread once (config#2474): an open flag whose repo had no flag at the last
#      pass (a flag raised after an earlier card was withdrawn is new; a SHA that replaces a standing card is not).
#      The order's `flags.open` carries `card_kind`, `key` and `new`, and wake.seen `flag_new` holds the
#      `<repo> <sha> <raised-at>` keys already handed over; the woken tick reports the card (charter step 9).
#      A queued approval that waits over 30 minutes wakes the thread once (config#1518): tick-prep lists
#      every open flag the hub's promotion queue holds in `flags.queued`, and one waiting over 30 minutes
#      carries `key` `<repo> <sha>` and `new`. wake.seen `promotion_queued` holds the keys already handed
#      over; the woken tick reports the stuck queue (charter step 16a).
#      A green push to a deploy repo's main that nobody flagged wakes the thread too (example_conf#1428):
#      the order's `unflagged` lists each repo and SHA, and wake.seen `unflagged` lists the `<repo> <sha>`
#      keys already handed over, so each wakes once; the woken tick verifies and flags (charter step 16a).
#      A change in the open high or critical Dependabot alert set wakes the thread too (example_conf#1662,
#      #1894): the order's `security_alerts` is one summary entry with a finished `CRITICAL:` line, and wake.seen
#      `security_alerts` lists the keys already handed over, so each set wakes once; the woken tick sends the line.
#      The overnight review wakes the thread once a day (example_conf#1510): from 04:00 Sydney, once the exhosta
#      session-tasks run has written its heartbeat (or at 09:00 without one), the order's `overnight` entry is
#      due and new, and wake.seen `overnight` lists the `overnight <date>` keys handed over; `overnight_at`
#      is when the last one went out, the start of the next pass's stars and capture files.
#   4-quota. At zero GitHub quota the run fails fast (example_conf#1749). backlog-labels.py backed off 60, 120
#      and 240 s on a rate limit, per call, and on 24 and 26 Nov 2026 six runs sat blocked 546-600 s until the
#      unit's 10-minute timeout killed them, logging nothing. The run sets BACKLOG_LABELS_RETRIES=0 for its
#      backlog reads (tick-prep's reader inherits it): a rate limit ends the run at once as a failure and
#      writes `quota: GitHub rate limit hit reading <what> ...` to events.log, in seconds, with no wake.
#   5. Any failure (the fetch, gh, loop-state, t3, a missing token or thread file)
#      wakes nothing and exits 1. It pushes once (Telegram heartbeat on exhosta, brrr on HSTB)
#      only when the incident is sustained: LOOP_WAKE_SUSTAIN_RUNS (default 2) consecutive failed
#      runs, about 20 minutes on the poll (example_conf#1689). A one-off failure, at any hour, goes to the
#      journal and events.log (`failure held`) and nothing else; a sustained one pushes at any hour. A
#      loop-state 502/503/504 or refusal while a deploy.sh runs on this host (LOOP_WAKE_DEPLOY_PROBE
#      replaces the /proc look) is an expected restart and never counts. Further failures push nothing
#      until a run succeeds again. One
#      exception: a failed post for one role while the other answered wake: true
#      still sends the tick, because the answered wake's 10 min acknowledgement
#      clock is already running; the failure is then reported.
#   5a. A dead tick pushes the owner once (example_conf#1622, owner decision 9): a loop-state 401/403 (on
#      /wake/check or the directives read over /mcp) or a gather failure that stops the tick's own step 1 at
#      GATE-STOP (deploy copy update, directives read, needs:owner listing) once it is sustained as in 5; an
#      auth failure pushes at once. On 22 Nov 2026 the tick sat in
#      GATE-STOP from 20:12 AEDT, loop-wake logged a 401 at 20:35 and 21:05, and nobody was pushed until 21:16.
#      One brrr-notify push per incident, title `Aquila tick down`, normal level (`active`, never critical),
#      body `<reason> at <HH:MM AEDT>`, on both hosts; the incident is recorded in <state>/dead-tick.alerted
#      (`<epoch> <reason>`) and events.log gets `dead-tick alert sent: <reason>` (or `failed`, or `not pushed
#      (no brrr-notify)`). Later runs in the same incident push nothing. The next run that reaches loop-state
#      without an auth failure (a role's /wake/check answered, or a tick sent) removes the marker and logs
#      `dead-tick alert cleared`. A push failure is logged, never fatal. The step 5 push is suppressed for
#      the same incident once the 5a push went out (`dead-tick.alerted` holds a `pushed` line; events.log gets
#      `failure push suppressed`), so one outage is one push (example_conf#1734). If 5a did not push (no
#      brrr-notify, or a failed push), step 5 still pushes.
#      With LOOP_WAKE_NOTIFY_CMD set (a replaced channel) the alert is not pushed; the marker and the log line
#      are still written.
#
# --dry-run: gathers the inputs (without updating the deploy copy) and prints the
# body it would post. It posts nothing: a wake: true answer would start the 10 min
# acknowledgement clock with no tick to answer it, and the primary would read as
# stalled. Sends nothing, pushes nothing, writes no state.
#
# Settings (environment; the units set LOOP_WAKE_HOST):
#   LOOP_WAKE_HOST (hstb|exhosta; default exhosta when `hostname` is exhosta, else hstb)
#   LOOP_WAKE_URL (https://<exhosta tailnet name>:3791; the name is the private value EXAMPLE_REPO_TAILNET_HOST_EXHOSTA,
#   from the environment or ~/.argus/private/, scripts/private-value.sh --sync writes it; on exhosta with neither,
#   http://127.0.0.1:3791, or LOOP_STATE_LOCAL_URL: hooks/directives_effective.py --loop-state-url resolves it)
#   LOOP_WAKE_REPO (~/repos/agent-loop, the deploy copy)
#   LOOP_WAKE_STATE_DIR (~/.argus/loop-wake)   LOOP_WAKE_TOKEN_DIR (~/.argus/loop-state)
#   LOOP_WAKE_LOCK (/tmp/example_conf-deploy.lock, shared with the ticks' step 1)
#   LOOP_WAKE_TICK_PENDING_MAX (7200, seconds a recorded tick counts as outstanding on a busy thread)
#   LOOP_WAKE_TICK_IDLE_MAX (900)   LOOP_WAKE_TICK_PROMPT_GRACE (120): seconds of no thread activity, with and without a
#   pending prompt, before an outstanding tick is called stuck
#   LOOP_WAKE_COMPACT_AT (250000)   LOOP_WAKE_COMPACT_COOLDOWN (1800, seconds)
#   LOOP_WAKE_FAILOVER_VETO_MAX (7200)   LOOP_WAKE_TAILSCALE_BIN (tailscale on PATH): the failover veto's cap in seconds and its ping binary
#   LOOP_WAKE_ANSWER_WAIT (90)   LOOP_WAKE_ANSWER_POLL (5): seconds to wait for a run after a webhook POST, per post, and between looks
#   The tick webhook URL file is <LOOP_WAKE_STATE_DIR>/tick-webhook.url (mode 600; /report-to-aquila reads the same one).
#   LOOP_WAKE_TICK_PREP (<deploy copy>/hooks/tick-prep.py): set by tests (tick-prep's own seams are in its header)
#   LOOP_WAKE_OPEN_THREAD (<deploy copy>/envs/homelab/scripts/t3-open-thread.sh)   LOOP_WAKE_STANDBY_PROJECT (the
#   `direction` workspace of envs/wsl2/charters.txt, ~/aquila): the standby thread's helper and project, set by tests
#   LOOP_WAKE_PROC_DIR (/proc)   LOOP_WAKE_SYDNEY_TIME (HH:MM; the Sydney clock): the gate inputs, set by tests
#   LOOP_WAKE_T3_BIN (t3 on PATH, else the active build in ~/.t3/runtime)
#   LOOP_WAKE_SUSTAIN_RUNS (2): consecutive failed runs before an incident pushes   LOOP_WAKE_DEPLOY_PROBE: a command whose
#   exit 0 means a deploy is running here (default: a deploy.sh process under LOOP_WAKE_PROC_DIR); tests set both
#   LOOP_WAKE_NOTIFY_CMD: called as `<cmd> error <line>` instead of the default channel (no dead-tick push then).
set -uo pipefail

usage() { echo "usage: loop-wake.sh direction [--dry-run]" >&2; exit 64; }

[ "${1:-}" = direction ] || usage
DRY_RUN=false
case "${2:-}" in
  --dry-run) DRY_RUN=true ;;
  "") ;;
  *) usage ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
# shellcheck source=scripts/config-root.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)/scripts/config-root.sh"
DEPLOY="${LOOP_WAKE_REPO:-$(config_deploy_copy)}"
STATE_DIR="${LOOP_WAKE_STATE_DIR:-$HOME/.argus/loop-wake}"
TOKEN_DIR="${LOOP_WAKE_TOKEN_DIR:-$HOME/.argus/loop-state}"
THREAD_FILE="$STATE_DIR/direction.thread"
FAILING="$STATE_DIR/direction.failing"
COMPACT_STATE="$STATE_DIR/direction.compact"
TICK_STATE="$STATE_DIR/direction.tick"
HOOK_FILE="$STATE_DIR/tick-webhook.url"
OPEN_THREAD="${LOOP_WAKE_OPEN_THREAD:-$REPO_ROOT/envs/homelab/scripts/t3-open-thread.sh}"
# shellcheck source=hooks/tick-wake-state.sh
source "$(dirname "${BASH_SOURCE[0]:-$0}")/tick-wake-state.sh"
TICK_PENDING_MAX="${LOOP_WAKE_TICK_PENDING_MAX:-7200}"
COMPACT_AT="${LOOP_WAKE_COMPACT_AT:-250000}"
COMPACT_COOLDOWN="${LOOP_WAKE_COMPACT_COOLDOWN:-1800}"
ANSWER_WAIT="${LOOP_WAKE_ANSWER_WAIT:-90}"
ANSWER_POLL="${LOOP_WAKE_ANSWER_POLL:-5}"
if [ -n "${LOOP_WAKE_HOST:-}" ]; then
  HOST="$LOOP_WAKE_HOST"
elif [ "$(hostname)" = exhosta ]; then
  HOST=exhosta
else
  HOST=hstb
fi
# The URL comes from the one resolver: LOOP_WAKE_URL, the private name, and on exhosta the local
# loop-state (example_conf#1492). Empty means none; the gather step reports it.
URL=$(python3 "$REPO_ROOT/hooks/directives_effective.py" --loop-state-url --host "$HOST" 2>/dev/null || true)
LOCK="${LOOP_WAKE_LOCK:-/tmp/example_conf-deploy.lock}"

# Webhook mode: the file exists and holds something. Only the file's presence is tested here;
# the URL is read inside post_webhook and nowhere else.
WEBHOOK=false
[ -n "$(head -n1 "$HOOK_FILE" 2>/dev/null | tr -d '[:space:]')" ] && WEBHOOK=true

# The roles this run asks about: the one thread holds both.
ROLES=(direction afk)
LABEL="direction+afk"

# The tick prompt, exactly as the charter carries it (tests/loop_wake.bats checks both).
PROMPT='[aquila-tick v1] Scheduled direction tick, not an owner turn. Run the tick checklist in CLAUDE.md.'

WORK=$(umask 077 && mktemp -d) || { echo "loop-wake: no temp dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

log() { echo "loop-wake $LABEL ($HOST): $*"; }

# ── Reporting ────────────────────────────────────────────────────────────────
# brrr_push MSG TITLE LEVEL: one brrr-notify push. 0 sent, 1 the push failed, 2 no brrr-notify here.
brrr_push() {
  local brrr=""
  brrr=$(command -v brrr-notify 2>/dev/null)
  [ -z "$brrr" ] && [ -x "$HOME/.local/bin/brrr-notify" ] && brrr="$HOME/.local/bin/brrr-notify"
  if [ -z "$brrr" ]; then
    log "no brrr-notify on this host; the failure is in the journal and $STATE_DIR/events.log only"
    return 2
  fi
  "$brrr" "$1" --title "$2" --thread loop-wake --level "$3" >/dev/null 2>&1 && return 0
  log "brrr-notify failed"
  return 1
}

default_push() {
  local msg="$1"
  if [ "$HOST" = exhosta ]; then
    # shellcheck source=../envs/homelab/scripts/session-tasks-telegram.sh
    . "$REPO_ROOT/envs/homelab/scripts/session-tasks-telegram.sh"
    send_session_tasks_heartbeat "$msg" "$STATE_DIR/events.log" loop-wake
    return 0
  fi
  brrr_push "$msg" loop-wake time-sensitive
  return 0
}

# ── Dead tick (example_conf#1622) ────────────────────────────────────────────
DEAD_TICK="$STATE_DIR/dead-tick.alerted"

# dead_tick_reason LINE: prints the incident a failure line stands for, or returns 1 when it is none.
dead_tick_reason() {
  local code
  if [[ "$1" =~ loop-state\ answered\ HTTP\ (401|403) ]]; then
    code="${BASH_REMATCH[1]}"
    echo "loop-state auth failed (HTTP $code)"
    return 0
  fi
  case "$1" in
    "deploy copy update failed"*) echo "GATE-STOP: deploy copy update failed" ;;
    "the directives could not be read from loop-state"*|"no directives version from loop-state"*)
      echo "GATE-STOP: directives read from loop-state failed" ;;
    "gh: the needs:owner listing failed"*) echo "GATE-STOP: needs:owner listing failed" ;;
    *) return 1 ;;
  esac
}

# dead_tick_alert LINE SUSTAINED: one push per incident; the marker holds it until a run reaches loop-state
# again. An auth failure pushes at once. A GATE-STOP pushes only once the incident is sustained (example_conf#1689:
# a single refused fetch cleared on the next run and still woke the owner at 05:30).
dead_tick_alert() {
  local reason body rc
  reason=$(dead_tick_reason "$1") || return 0
  [[ "$reason" == GATE-STOP* ]] && [ "${2:-true}" != true ] && return 0
  [ -e "$DEAD_TICK" ] && return 0
  printf '%s %s\n' "$(date +%s)" "$reason" >"$DEAD_TICK"
  body="$reason at $(TZ=Australia/Sydney date '+%H:%M %Z') ($HOST)"
  if [ -n "${LOOP_WAKE_NOTIFY_CMD:-}" ]; then
    echo "$(date -u +%FT%TZ) dead-tick alert not pushed (LOOP_WAKE_NOTIFY_CMD set): $reason" >>"$STATE_DIR/events.log"
    return 0
  fi
  brrr_push "$body" "Aquila tick down" active
  rc=$?
  case "$rc" in
    0)
      printf 'pushed\n' >>"$DEAD_TICK"
      echo "$(date -u +%FT%TZ) dead-tick alert sent: $reason" >>"$STATE_DIR/events.log"
      ;;
    2) echo "$(date -u +%FT%TZ) dead-tick alert not pushed (no brrr-notify): $reason" >>"$STATE_DIR/events.log" ;;
    *) echo "$(date -u +%FT%TZ) dead-tick alert failed: $reason" >>"$STATE_DIR/events.log" ;;
  esac
  return 0
}

# dead_tick_pushed: true when the dead-tick push for the current incident went out (marker line 2 `pushed`).
dead_tick_pushed() {
  [ -e "$DEAD_TICK" ] && grep -qx pushed "$DEAD_TICK"
}

# dead_tick_clear: loop-state answered this run without an auth failure, so the incident is over.
dead_tick_clear() {
  [ -e "$DEAD_TICK" ] || return 0
  [[ "$ASK_ERR" =~ loop-state\ answered\ HTTP\ (401|403) ]] && return 0
  rm -f "$DEAD_TICK"
  echo "$(date -u +%FT%TZ) dead-tick alert cleared" >>"$STATE_DIR/events.log"
  log "dead-tick alert cleared"
}

# ── Unanswered wake (example_conf#1639) ──────────────────────────────────────
UNANSWERED="$STATE_DIR/wake-unanswered.alerted"

# wake_unanswered_alert REASONS: one push per incident, brrr on both hosts (exhosta has no owner chat). With
# LOOP_WAKE_NOTIFY_CMD set the replaced channel gets it as `<cmd> error <line>`. The marker holds later
# polls of the same incident quiet until a webhook is answered again.
wake_unanswered_alert() {
  local body rc
  body="wake_unanswered: no run started on $THREAD after the tick webhook ($1) at $(TZ=Australia/Sydney date '+%H:%M %Z') ($HOST)"
  echo "$(date -u +%FT%TZ) wake_unanswered ($1)" >>"$STATE_DIR/events.log"
  log "wake_unanswered: no run started on $THREAD after two webhook posts ($1)"
  [ -e "$UNANSWERED" ] && return 0
  printf '%s %s\n' "$(date +%s)" "$1" >"$UNANSWERED"
  if [ -n "${LOOP_WAKE_NOTIFY_CMD:-}" ]; then
    "$LOOP_WAKE_NOTIFY_CMD" error "$body" || log "notify command failed"
    return 0
  fi
  brrr_push "$body" "Aquila wake unanswered" active
  rc=$?
  case "$rc" in
    0) echo "$(date -u +%FT%TZ) wake_unanswered alert sent" >>"$STATE_DIR/events.log" ;;
    2) echo "$(date -u +%FT%TZ) wake_unanswered alert not pushed (no brrr-notify)" >>"$STATE_DIR/events.log" ;;
    *) echo "$(date -u +%FT%TZ) wake_unanswered alert failed" >>"$STATE_DIR/events.log" ;;
  esac
}

wake_unanswered_clear() {
  [ -e "$UNANSWERED" ] || return 0
  rm -f "$UNANSWERED"
  echo "$(date -u +%FT%TZ) wake_unanswered cleared" >>"$STATE_DIR/events.log"
  log "wake_unanswered cleared"
}

# ── Stuck tick (example_conf#1747) ───────────────────────────────────────────
# A tick that is queued or running holds every wake back, so a tick that cannot move (an approval prompt
# nobody answers, a hung turn) stops the whole loop with each poll logging only `tick skipped: one queued`.
# From 03:13 to 05:38 AEDT on 26 Nov 2026 the tick sat on a prompt raised by its own `gh api -X POST
# .../assignees` and five polls were skipped. With a tick queued, the run reads the thread's
# `pendingRequestCount` and `updatedAt`: a prompt pending for TICK_PROMPT_GRACE, or no activity for
# TICK_IDLE_MAX, on a thread that is busy, pushes once per incident (title `Aquila tick stuck`, level `active`).
TICK_STUCK="$STATE_DIR/tick-stuck.alerted"
TICK_IDLE_MAX="${LOOP_WAKE_TICK_IDLE_MAX:-900}"
TICK_PROMPT_GRACE="${LOOP_WAKE_TICK_PROMPT_GRACE:-120}"

# tick_stuck_alert REASON: one push per incident, the marker holding later polls quiet until the thread moves again.
# With LOOP_WAKE_NOTIFY_CMD set the replaced channel gets it as `<cmd> error <line>`.
tick_stuck_alert() {
  local body rc
  body="$1 at $(TZ=Australia/Sydney date '+%H:%M %Z') ($HOST)"
  log "$body"
  [ -e "$TICK_STUCK" ] && return 0
  printf '%s %s\n' "$(date +%s)" "$1" >"$TICK_STUCK"
  if [ -n "${LOOP_WAKE_NOTIFY_CMD:-}" ]; then
    "$LOOP_WAKE_NOTIFY_CMD" error "$body" || log "notify command failed"
    echo "$(date -u +%FT%TZ) tick stuck alert sent: $1" >>"$STATE_DIR/events.log"
    return 0
  fi
  brrr_push "$body" "Aquila tick stuck" active
  rc=$?
  case "$rc" in
    0) echo "$(date -u +%FT%TZ) tick stuck alert sent: $1" >>"$STATE_DIR/events.log" ;;
    2) echo "$(date -u +%FT%TZ) tick stuck alert not pushed (no brrr-notify): $1" >>"$STATE_DIR/events.log" ;;
    *) echo "$(date -u +%FT%TZ) tick stuck alert failed: $1" >>"$STATE_DIR/events.log" ;;
  esac
}

tick_stuck_clear() {
  [ -e "$TICK_STUCK" ] || return 0
  rm -f "$TICK_STUCK"
  echo "$(date -u +%FT%TZ) tick stuck cleared" >>"$STATE_DIR/events.log"
  log "tick stuck cleared"
}

# tick_stuck_check: called with a tick queued or running. Reads the thread afresh (the earlier read is only made
# when a send record exists). A thread that cannot be read, or reports no updatedAt, is neither alerted on nor
# cleared. An idle thread, or one moving within the limits, ends an incident.
tick_stuck_check() {
  local verdict kind pending minutes
  if ! "$T3" thread show "$THREAD" --messages 0 --json >"$WORK/stuck-show.json" 2>"$WORK/stuck-show.err"; then
    log "could not read $THREAD to look for a stuck tick ($(head -n1 "$WORK/stuck-show.err" 2>/dev/null))"
    return 0
  fi
  verdict=$(python3 - "$WORK/stuck-show.json" "$TICK_PROMPT_GRACE" "$TICK_IDLE_MAX" <<'PY' 2>/dev/null
import json, sys
from datetime import datetime, timezone
t = json.load(open(sys.argv[1]))["thread"]
grace, idle_max = int(sys.argv[2]), int(sys.argv[3])
if t.get("activeRunId") is None and t.get("status") != "running":
    print("idle")
    sys.exit()
try:
    updated = datetime.fromisoformat(str(t.get("updatedAt")).replace("Z", "+00:00"))
    age = int((datetime.now(timezone.utc) - updated).total_seconds())
except ValueError:
    print("unknown")
    sys.exit()
pending = t.get("pendingRequestCount")
pending = pending if isinstance(pending, int) and not isinstance(pending, bool) and pending > 0 else 0
if pending and age >= grace:
    print("prompt {} {}".format(pending, age // 60))
elif age >= idle_max:
    print("idle_for 0 {}".format(age // 60))
else:
    print("moving")
PY
  ) || { log "could not work out whether the tick on $THREAD is stuck"; return 0; }
  read -r kind pending minutes <<<"$verdict"
  case "$kind" in
    prompt)
      tick_stuck_alert "tick stuck: an approval prompt has waited ${minutes} min on $THREAD ($pending pending), every wake is skipped behind it" ;;
    idle_for)
      tick_stuck_alert "tick stuck: no activity on $THREAD for ${minutes} min, every wake is skipped behind it" ;;
    unknown) ;;
    *) tick_stuck_clear ;;
  esac
}

# expected_restart LINE: true when LINE is loop-state refusing or answering 502/503/504 while an argus deploy
# runs on this host (deploy.sh in /proc, or LOOP_WAKE_DEPLOY_PROBE): the deploy restarts loop-state-mcp, so
# the failure is a one-off whatever the run count (example_conf#1689).
expected_restart() {
  local f
  [[ "$1" =~ loop-state\ (answered\ HTTP\ 50[234]|unreachable)|could\ not\ be\ read\ from\ loop-state.*(refused|50[234]) ]] || return 1
  if [ -n "${LOOP_WAKE_DEPLOY_PROBE:-}" ]; then
    "$LOOP_WAKE_DEPLOY_PROBE"
    return
  fi
  for f in "${LOOP_WAKE_PROC_DIR:-/proc}"/[0-9]*/cmdline; do
    [ -r "$f" ] || continue
    grep -q -E '(^|[ /])deploy\.sh( |$)' < <(tr '\0' ' ' <"$f" 2>/dev/null) && return 0
  done
  return 1
}

# fail LINE: wake nothing, exit 1. The owner is pushed once per incident, and only when the incident is
# sustained: LOOP_WAKE_SUSTAIN_RUNS (default 2) consecutive failed runs, about 20 minutes on the poll. A
# one-off goes to the journal and events.log only, at any hour; a sustained one pushes at any hour
# (example_conf#1689). The incident file holds the first failure on line 1, `runs=N` and `pushed`.
fail() {
  local msg="❌ loop-wake $LABEL ($HOST): $*"
  local runs=1 prior first sustained=false pushed=false need="${LOOP_WAKE_SUSTAIN_RUNS:-2}"
  log "$*"
  if $DRY_RUN; then exit 1; fi
  mkdir -p "$STATE_DIR"
  echo "$(date -u +%FT%TZ) error $msg" >>"$STATE_DIR/events.log"
  if expected_restart "$*"; then
    echo "$(date -u +%FT%TZ) failure held: expected restart during a deploy: $*" >>"$STATE_DIR/events.log"
    log "expected restart during a deploy: one-off, nothing pushed"
    dead_tick_alert "$*" false
    exit 1
  fi
  first="$(date -u +%FT%TZ) $msg"
  if [ -e "$FAILING" ]; then
    first=$(head -n1 "$FAILING")
    prior=$(sed -n 's/^runs=//p' "$FAILING" | head -n1)
    runs=$(( ${prior:-0} + 1 ))
    # A file from before example_conf#1689 holds the first line only: that incident was already pushed.
    if [ -z "$prior" ] || grep -q '^pushed$' "$FAILING"; then pushed=true; fi
  fi
  [ "$runs" -ge "$need" ] && sustained=true
  dead_tick_alert "$*" "$sustained"
  if ! $sustained; then
    printf '%s\nruns=%s\n' "$first" "$runs" >"$FAILING"
    echo "$(date -u +%FT%TZ) failure held (run $runs of $need): $*" >>"$STATE_DIR/events.log"
    log "one-off failure (run $runs of $need): journal and events.log only, nothing pushed"
    exit 1
  fi
  if $pushed; then
    log "still failing since $(printf '%s' "$first" | head -c 20); already reported, no wake until it recovers"
    exit 1
  fi
  printf '%s\nruns=%s\npushed\n' "$first" "$runs" >"$FAILING"
  if [ -n "${LOOP_WAKE_NOTIFY_CMD:-}" ]; then
    "$LOOP_WAKE_NOTIFY_CMD" error "$msg" || log "notify command failed"
  elif dead_tick_pushed; then
    echo "$(date -u +%FT%TZ) failure push suppressed: dead-tick alert already sent for this incident: $*" >>"$STATE_DIR/events.log"
    log "failure push suppressed: the dead-tick alert already went out for this incident"
  else
    default_push "$msg"
  fi
  exit 1
}

# gh_read_fail WHAT ERRFILE: a backlog read failed. When the error is GitHub's rate limit (quota at zero), write a
# `quota` line to events.log first (example_conf#1749); either way the failure text is the one the dead-tick
# matcher already knows ("gh: the needs:owner listing failed"), so nothing downstream changes.
gh_read_fail() {
  local err
  err=$(tail -n1 "$2" 2>/dev/null)
  if [[ "${err,,}" =~ rate\ limit|http\ 429|abuse\ detection ]] && ! $DRY_RUN; then
    mkdir -p "$STATE_DIR"
    echo "$(date -u +%FT%TZ) quota: GitHub rate limit hit reading $1, run ended without waiting: $err" >>"$STATE_DIR/events.log"
  fi
  fail "gh: $1 failed: $err"
}

# ── Gather ───────────────────────────────────────────────────────────────────
[ -n "$URL" ] || fail "no loop-state URL: set LOOP_WAKE_URL or EXAMPLE_REPO_TAILNET_HOST_EXHOSTA (scripts/private-value.sh --sync writes it)"
for role in "${ROLES[@]}"; do
  [ -s "$TOKEN_DIR/$role.token" ] || fail "no role token at $TOKEN_DIR/$role.token (scripts/loop-state-client-token.sh writes it)"
done
[ -s "$THREAD_FILE" ] || fail "no thread at $THREAD_FILE: the direction thread writes it in its charter's wake step"
THREAD=$(head -n1 "$THREAD_FILE" | tr -d '[:space:]')
[ -n "$THREAD" ] || fail "$THREAD_FILE is blank"

# The deploy copy rests detached at origin/deploy and never follows main (example_conf#1133).
# The script lives in this checkout, which is the deploy copy.
if $DRY_RUN; then
  log "would move the deploy copy $DEPLOY to origin/deploy (scripts/sync-deploy-copy.sh, under the lock)"
elif ! EXAMPLE_REPO_PRIMARY="$DEPLOY" \
    flock -w 120 "$LOCK" bash "$REPO_ROOT/scripts/sync-deploy-copy.sh" >"$WORK/git.err" 2>&1; then
  fail "deploy copy update failed: $(head -n1 "$WORK/git.err")"
fi

# The directives: loop-state's record, read once (example_conf#1154). The helper takes the URL
# and token directory from these two variables and keeps the result in $WORK/directives.json,
# so the fields below are read from that file without a second request. The effective
# max_slots and host_caps have the time-boxed owner overrides applied (example_conf#1096).
EFFECTIVE="$DEPLOY/hooks/directives_effective.py"
export LOOP_WAKE_URL="$URL" LOOP_WAKE_TOKEN_DIR="$TOKEN_DIR"
VERSION=$(python3 "$EFFECTIVE" --save "$WORK/directives.json" --field version 2>"$WORK/eff.err") \
  || fail "the directives could not be read from loop-state: $(head -n1 "$WORK/eff.err")"
[ -n "$VERSION" ] || fail "no directives version from loop-state"
# A `fail` inside $(...) would only end the subshell, so each read carries its own `|| fail`.
MAX_SLOTS=$(python3 "$EFFECTIVE" --file "$WORK/directives.json" --field max_slots 2>"$WORK/eff.err") \
  || fail "directives overrides could not be applied: $(head -n1 "$WORK/eff.err")"
HOST_CAPS=$(python3 "$EFFECTIVE" --file "$WORK/directives.json" --field host_caps 2>"$WORK/eff.err") \
  || fail "directives overrides could not be applied: $(head -n1 "$WORK/eff.err")"
RESERVE_PERCENT=$(python3 "$EFFECTIVE" --file "$WORK/directives.json" --field reserve_percent 2>"$WORK/eff.err") \
  || fail "directives overrides could not be applied: $(head -n1 "$WORK/eff.err")"
# A live ignore_weekly_budget override (example_conf#1573): the weekly figures go to neither body nor saved file.
IGNORE_WEEKLY=$(python3 "$EFFECTIVE" --file "$WORK/directives.json" --field ignore_weekly_budget 2>"$WORK/eff.err") \
  || fail "directives overrides could not be applied: $(head -n1 "$WORK/eff.err")"
# No-failover order on exhosta (config#2179): honour directives (HSTB-only / no exhosta failover,
# lifted only by a live allow_lease_failover override) and fail closed on any read or check error.
FAILOVER_BARRED=false
if [ "$HOST" = exhosta ]; then
  FAILOVER_BARRED=true
  FAILOVER_BARRED_OUT=$(python3 - "$WORK/directives.json" "$DEPLOY/hooks" <<'PY' 2>"$WORK/failover-bar.err"
import json, sys
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[2])
from directives_effective import directives_entry, entry_data, exhosta_failover_barred
entry = directives_entry(json.load(open(sys.argv[1])))
print("true" if exhosta_failover_barred(entry_data(entry), datetime.now(timezone.utc)) else "false")
PY
  ) || FAILOVER_BARRED_OUT="error"
  case "$FAILOVER_BARRED_OUT" in
    false) FAILOVER_BARRED=false ;;
    true) FAILOVER_BARRED=true ;;
    *)
      FAILOVER_BARRED=true
      log "failover barred (fail closed): could not check directives no-failover order ($(head -n1 "$WORK/failover-bar.err" 2>/dev/null))"
      ;;
  esac
fi

WORKSPACE=$(sed -n "s/^direction://p" "$REPO_ROOT/envs/wsl2/charters.txt" | head -n1)
WORKSPACE="${WORKSPACE%%:*}"
WORKSPACE="${WORKSPACE/#\~/$HOME}"
STANDBY_PROJECT="${LOOP_WAKE_STANDBY_PROJECT:-${WORKSPACE:-$HOME/aquila}}"
BUDGET=$(command -v budget-signals 2>/dev/null || echo "$DEPLOY/envs/wsl2/bin/budget-signals")
# With no mapped workspace the budget is read for the current directory.
if [ -n "$WORKSPACE" ]; then
  "$BUDGET" --cwd "$WORKSPACE" >"$WORK/budget.json" 2>/dev/null || true
else
  "$BUDGET" >"$WORK/budget.json" 2>/dev/null || true
fi

# The direction thread's context, for the saved file and the compaction check below
# (example_conf#1262). Empty when budget-signals has no reading.
CONTEXT_TOKENS=$(python3 -c '
import json, sys
try:
    v = json.load(open(sys.argv[1])).get("context_tokens")
except (OSError, ValueError, AttributeError):
    v = None
print(v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else "")' "$WORK/budget.json")

# Whether that figure still describes the thread (example_conf#1279): the epoch second of the request
# it came from ("" when budget-signals gives no context_at), and "pending" when the transcript's last
# compaction has no request after it, so the figure is the one from before the compaction.
CONTEXT_META=$(python3 -c '
import json, sys
from datetime import datetime
try:
    data = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    data = {}
epoch = ""
try:
    epoch = int(datetime.fromisoformat(str(data.get("context_at")).replace("Z", "+00:00")).timestamp())
except ValueError:
    pass
compaction = data.get("compaction")
pending = "pending" if isinstance(compaction, dict) and compaction.get("floor_tokens") is None else "live"
print(epoch, pending)' "$WORK/budget.json")
CONTEXT_AT="${CONTEXT_META% *}"
CONTEXT_PENDING="${CONTEXT_META#* }"

# The queue comes from per-repo REST listings, not `gh search issues`: the search
# index returned a different partial set on each run, 0 of 18 once (example_conf#794).
# A repo that cannot be listed fails the run here, so a shrunken set is never posted.
# No backoff (example_conf#1749): backlog-labels.py would wait 60, 120 and 240 s on a rate limit, per call, and
# at zero quota the run sat blocked until the unit's 10-minute timeout killed it. A run that hits the limit
# ends at once, logs a `quota` line and is polled again 10 or 30 minutes on. tick-prep's reader inherits it.
export BACKLOG_LABELS_RETRIES=0
python3 "$DEPLOY/hooks/backlog-labels.py" needs-owner >"$WORK/needs.json" 2>"$WORK/gh.err" \
  || gh_read_fail "the needs:owner listing" "$WORK/gh.err"

python3 "$DEPLOY/hooks/backlog-labels.py" queue --takeable >"$WORK/queue.tsv" 2>"$WORK/queue.err" \
  || gh_read_fail "the takeable queue" "$WORK/queue.err"
TAKEABLE=$(grep -c . "$WORK/queue.tsv")
# takeable_exempt (argus#1171): how many of those carry efficiency:orchestrator, the label whose
# slot is budget-exempt. loop-state cannot tell from `takeable`, so it wakes at no_new_slots
# only on this count (example_conf#1270).
python3 "$DEPLOY/hooks/backlog-labels.py" queue --takeable --no-refresh --label efficiency:orchestrator >"$WORK/queue-exempt.tsv" 2>"$WORK/queue-exempt.err" \
  || gh_read_fail "the takeable efficiency:orchestrator queue" "$WORK/queue-exempt.err"
TAKEABLE_EXEMPT=$(grep -c . "$WORK/queue-exempt.tsv" || true)

# The host's slot gates (example_conf#1261): the charter's Load, Memory and Disk gates and the
# host's Sydney quiet window (its host_gates quiet_window, default 00:30-05:00), read here without a model and sent as `host_gates_ok` on the afk
# check, so loop-state does not wake a tick for a free slot this host cannot fill (argus#1167). The
# limits are the directives' effective ones with this host's host_gates entry applied. Each blocking
# gate becomes one errors line in the charter's wording, saved in afk.json for the woken tick to
# quote in status_tick; a gate that cannot be read says so and does not block, as the charter has it.
PROC_DIR="${LOOP_WAKE_PROC_DIR:-/proc}"
SYDNEY_TIME="${LOOP_WAKE_SYDNEY_TIME:-$(TZ=Australia/Sydney date +%H:%M)}"
SYDNEY_ZONE="$(TZ=Australia/Sydney date +%Z)"
python3 "$EFFECTIVE" --file "$WORK/directives.json" --host "$HOST" >"$WORK/effective.json" 2>"$WORK/eff.err" \
  || fail "directives overrides could not be applied: $(head -n1 "$WORK/eff.err")"
DISK_USE=$(df --output=pcent / 2>/dev/null | tail -n 1 | tr -dc 0-9)
python3 - "$WORK" "$PROC_DIR" "$SYDNEY_TIME" "$SYDNEY_ZONE" "$DISK_USE" "$DEPLOY/hooks" <<'PY' || fail "could not read the host's slot gates"
import json, os, re, sys
work, proc, hhmm, zone, disk, hooks = sys.argv[1:7]
sys.path.insert(0, hooks)
from directives_effective import effective_quiet_window, in_quiet_window
limits = json.load(open(os.path.join(work, "effective.json")))


def number(key, default=None):
    value = limits.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    return value


def psi(name, kind):
    """avg60 of the `kind` line of /proc/pressure/<name> as text, or None when unreadable."""
    try:
        for line in open(os.path.join(proc, "pressure", name)):
            fields = line.split()
            if fields and fields[0] == kind:
                for field in fields[1:]:
                    if field.startswith("avg60="):
                        float(field[6:])
                        return field[6:]
    except (OSError, ValueError):
        pass
    return None


def load5():
    try:
        text = open(os.path.join(proc, "loadavg")).read().split()[1]
        float(text)
        return text
    except (OSError, ValueError, IndexError):
        return None


lines = []
blocked = False
load = load5()
max_load = number("max_load", 6)
max_io = number("max_io_pressure")
io = psi("io", "full") if max_io is not None else None
if max_io is not None and io is not None:
    if float(io) >= max_io:
        blocked = True
        lines.append(f"io gate: full avg60 {io} >= max_io_pressure {max_io}")
else:
    if max_io is not None:
        lines.append(f"io gate: /proc/pressure/io missing, falling back to load5 {load or 'unread'} vs max_load {max_load}")
    if load is None:
        lines.append("load gate: /proc/loadavg unreadable, not gating")
    elif float(load) >= max_load:
        blocked = True
        lines.append(f"load gate: load5 {load} >= max_load {max_load}")

match = re.fullmatch(r"(\d\d):(\d\d)", hhmm)
quiet_start, quiet_end = effective_quiet_window(limits)
if match and in_quiet_window(int(match[1]) * 60 + int(match[2]), (quiet_start, quiet_end)):
    blocked = True
    window = f"{quiet_start // 60:02d}:{quiet_start % 60:02d}–{quiet_end // 60:02d}:{quiet_end % 60:02d}"
    lines.append(f"load gate: {hhmm} {zone}, quiet window {window} (load5 {load or 'unread'})")

max_mem = number("max_memory_pressure")
if max_mem is not None:
    mem = psi("memory", "some")
    if mem is None:
        lines.append("memory gate: /proc/pressure/memory missing, not gating")
    elif float(mem) > max_mem:
        blocked = True
        lines.append(f"memory gate: some avg60 {mem} > max_memory_pressure {max_mem}")

max_disk = number("max_disk_percent")
if max_disk is not None:
    if not disk:
        lines.append("disk gate: df / unreadable, not gating")
    elif int(disk) > max_disk:
        blocked = True
        lines.append(f"disk gate: / {disk}% > max_disk_percent {max_disk}")

json.dump({"ok": not blocked, "errors": lines}, open(os.path.join(work, "gates.json"), "w"))
PY

# One body.<role>.json to post and one saved.<role>.json for the woken tick per role.
python3 - "$WORK" "$HOST" "$THREAD" "$VERSION" "$TAKEABLE" "$TAKEABLE_EXEMPT" "${MAX_SLOTS:-}" "${HOST_CAPS:-}" "${RESERVE_PERCENT:-}" "$CONTEXT_TOKENS" "$IGNORE_WEEKLY" "${ROLES[@]}" <<'PY' || fail "could not build the request from the gathered inputs"
import json, os, sys
from datetime import datetime, timezone
from zoneinfo import ZoneInfo
work, host, thread, version, takeable, takeable_exempt, max_slots, host_caps_arg, reserve, context, ignore_weekly = sys.argv[1:12]
roles = sys.argv[12:]
# Not in the /wake/check body: loop-state's strict wakeCheckBody has no host_caps. The woken tick reads it here.
host_caps = {h: int(n) for h, n in (pair.split("=") for pair in host_caps_arg.split(",") if pair)}
needs = json.load(open(os.path.join(work, "needs.json")))
needs_owner = [n["slot_key"] if n.get("slot_key") else f'{n["repository"]["nameWithOwner"]}#{n["number"]}' for n in needs]
errors = []
window = None
weekly_used = weekly_resets_at = weekly_pace = None
try:
    budget = json.load(open(os.path.join(work, "budget.json")))
    errors = [str(e) for e in budget.get("errors") or []]
    if isinstance(budget.get("window_used_percent"), (int, float)):
        window = budget["window_used_percent"]
    used, resets_at, pace = budget.get("weekly_used_percent"), budget.get("weekly_resets_at"), budget.get("weekly_pace")
    # The server takes the two weekly fields together or not at all (argus#862).
    # A live ignore_weekly_budget override sends none of them (example_conf#1573).
    if ignore_weekly != "true" and isinstance(used, (int, float)) and not isinstance(used, bool) and isinstance(resets_at, str) and resets_at:
        weekly_used, weekly_resets_at = used, resets_at
        if isinstance(pace, (int, float)) and not isinstance(pace, bool):
            weekly_pace = pace
except (OSError, ValueError, AttributeError):
    errors = ["budget-signals: no readable output"]

gates = json.load(open(os.path.join(work, "gates.json")))

try:
    reserve_percent = float(reserve) if 0 <= float(reserve) < 100 else None
    if reserve_percent is not None and reserve_percent == int(reserve_percent):
        reserve_percent = int(reserve_percent)
except ValueError:
    reserve_percent = None
gathered_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
for role in roles:
    body = {"role": role, "host": host, "thread_id": thread, "directives_version": version,
            "needs_owner": needs_owner}
    if window is not None:
        body["window_used_percent"] = window
    if weekly_used is not None:
        body["weekly_used_percent"] = weekly_used
        body["weekly_resets_at"] = weekly_resets_at
    if reserve_percent is not None:
        body["reserve_percent"] = reserve_percent
    if role == "afk":
        body["takeable"] = int(takeable)
        if int(takeable_exempt) > 0:
            body["takeable_exempt"] = int(takeable_exempt)
        body["host_gates_ok"] = gates["ok"]
    json.dump(body, open(os.path.join(work, f"body.{role}.json"), "w"))
    saved = dict(body, errors=errors + gates["errors"] if role == "afk" else errors, gathered_at=gathered_at)
    # The tick quotes the reset in Sydney time and never converts the UTC value itself (example_conf#1589).
    # Saved only: the posted body has no such field.
    if weekly_resets_at is not None:
        try:
            instant = datetime.fromisoformat(weekly_resets_at.replace("Z", "+00:00"))
            if instant.tzinfo is not None:
                saved["weekly_resets_at_local"] = instant.astimezone(ZoneInfo("Australia/Sydney")).strftime("%a %d %b %Y, %H:%M %Z")
        except ValueError:
            pass
    if weekly_pace is not None:
        saved["weekly_pace"] = weekly_pace
    if role == "direction" and context.isdigit():
        saved["context_tokens"] = int(context)
    if role == "afk" and max_slots.isdigit():
        saved["slot_cap"] = int(max_slots)
    if role == "afk" and host_caps:
        saved["host_caps"] = host_caps
    json.dump(saved, open(os.path.join(work, f"saved.{role}.json"), "w"))
PY

T3="${LOOP_WAKE_T3_BIN:-$(command -v t3 2>/dev/null)}"
if [ -z "$T3" ]; then
  ACTIVE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["activeVersion"])' \
    "${T3CODE_HOME:-$HOME/.t3}/runtime/service-state.json" 2>/dev/null)
  T3="${T3CODE_HOME:-$HOME/.t3}/runtime/versions/$ACTIVE/t3"
fi

# A tick this script sent that is still waiting or running (example_conf#1394): the record in
# TICK_STATE and a turn active on the thread that is a tick, not an owner turn or a nudge (example_conf#1567).
# A thread seen idle means the tick has run, so the record goes; a record older than TICK_PENDING_MAX is stale; a thread that cannot be read does not
# hold the tick back. Tick-prep still runs while one is outstanding (example_conf#1569).
TICK_QUEUED=false
if ! $DRY_RUN && [ -e "$TICK_STATE" ]; then
  if "$T3" thread show "$THREAD" --messages 30 --json >"$WORK/tick-show.json" 2>"$WORK/tick-show.err" \
    && TICK_THREAD=$(python3 - "$WORK/tick-show.json" "$WEBHOOK" <<'PY' 2>/dev/null
import json, re, sys
doc = json.load(open(sys.argv[1]))
t = doc["thread"]
if t.get("activeRunId") is None and t.get("status") != "running":
    print("idle")
    sys.exit()
# Busy with a turn that is not a tick: the tick this script sent has run, and an owner turn or a nudge is
# active now (example_conf#1567). Only a tick prompt in the messages of the active run or a later one means
# a tick is waiting or running. A webhook tick never shows in the thread, and an active run missing from the
# messages read cannot be told apart: both stay "busy", the hold-back of example_conf#1394.
def ordinal(run_id):
    found = re.search(r":ordinal:(\d+)$", run_id) if isinstance(run_id, str) else None
    return int(found.group(1)) if found else None
active = ordinal(t.get("activeRunId"))
messages = doc.get("messages")
if sys.argv[2] == "true" or active is None or not isinstance(messages, list):
    print("busy")
    sys.exit()
users = [(ordinal(m.get("runId")), str(m.get("text", ""))) for m in messages if isinstance(m, dict) and m.get("role") == "user"]
current = [(n, text) for n, text in users if n is not None and n >= active]
if not any(n == active for n, _ in current) or any(text.startswith("[aquila-tick") for _, text in current):
    print("busy")
else:
    print("other")
PY
    ); then
    TICK_SENT=$(head -n1 "$TICK_STATE" 2>/dev/null | tr -d '[:space:]')
    if [ "$TICK_THREAD" = idle ]; then
      rm -f "$TICK_STATE"
      # A webhook tick that has not started does not show in the thread either, so an idle thread says
      # nothing about it: the markers there are cleared by tick-read.sh or by their age.
      $WEBHOOK || rm -f "$TICK_WAKE_QUEUED_FILE" "$TICK_WAKE_RUNNING_FILE"
    elif [ "$TICK_THREAD" = other ]; then
      log "a turn that is not a tick is active on $THREAD: the tick sent earlier has run, not holding the tick back"
      $WEBHOOK || rm -f "$TICK_WAKE_QUEUED_FILE" "$TICK_WAKE_RUNNING_FILE"
    elif [[ "$TICK_SENT" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - TICK_SENT )) -lt "$TICK_PENDING_MAX" ]; then
      TICK_QUEUED=true
    else
      log "the tick record is older than ${TICK_PENDING_MAX}s with a turn still active on $THREAD: stale, not holding the tick back"
      rm -f "$TICK_STATE"
    fi
  else
    log "could not read $THREAD to look for a queued tick ($(head -n1 "$WORK/tick-show.err" 2>/dev/null)); not holding the tick back"
  fi
fi

# A tick that hooks/tick-webhook-post.sh queued, or that scripts/tick-read.sh started, is as outstanding as one
# this script sent, and a webhook tick never shows in the thread (example_conf#1569).
! $DRY_RUN && ! $TICK_QUEUED && tick_wake_active && TICK_QUEUED=true

# ── Tick prep ────────────────────────────────────────────────────────────────
# The routine tick steps, run without a model (example_conf#1263). A failure here is reported
# like any other, after the wake, and never stops a wake loop-state asked for.
TICK_PREP="${LOOP_WAKE_TICK_PREP:-$DEPLOY/hooks/tick-prep.py}"
PREP_ERR=""
NEEDS_MODEL=false
PREP_OK=false
PREP_REASONS=""
WAVE_NOW=""
# It runs while a tick is queued or running too (example_conf#1569): a tick that is nearly always queued
# otherwise ran on a work order 35-37 minutes old. The order saved below is the one the queued tick reads at its
# start, and a running tick re-reads it at its end because the wake that is skipped is recorded as merged.
if [ -f "$TICK_PREP" ]; then
  PREP_ARGS=(--state-dir "$STATE_DIR" --out "$WORK/work-order.json" --directives "$WORK/directives.json" --host "$HOST")
  $DRY_RUN && PREP_ARGS+=(--no-state)
  if python3 "$TICK_PREP" "${PREP_ARGS[@]}" 2>"$WORK/prep.err" \
    && PREP=$(python3 - "$WORK/work-order.json" 2>"$WORK/prep.err" <<'PY'
import json, sys
order = json.load(open(sys.argv[1]))
if not isinstance(order.get("needs_model"), bool) or not isinstance(order.get("reasons"), list):
    sys.exit("the work order has no needs_model and reasons")
now = order["wave_check"].get("now", "") if isinstance(order.get("wave_check"), dict) else ""
print("{}|{}|{}".format("true" if order["needs_model"] else "false", ", ".join(str(r) for r in order["reasons"]), now))
PY
    ); then
    IFS="|" read -r NEEDS_MODEL PREP_REASONS WAVE_NOW <<<"$PREP"
    PREP_OK=true
    log "tick-prep: needs_model $NEEDS_MODEL${PREP_REASONS:+ ($PREP_REASONS)}"
  else
    PREP_ERR="tick-prep: $(tail -n1 "$WORK/prep.err")"
    NEEDS_MODEL=false
    $DRY_RUN || rm -f "$STATE_DIR/work-order.json"
  fi
fi

if $DRY_RUN; then
  if $WEBHOOK; then
    log "would POST $URL/wake/check for ${ROLES[*]}, and POST the tick webhook ($HOOK_FILE) on wake: true:"
  else
    log "would POST $URL/wake/check for ${ROLES[*]}, and send the tick prompt to $THREAD on wake: true:"
  fi
  for role in "${ROLES[@]}"; do python3 -m json.tool "$WORK/body.$role.json"; done
  if $WEBHOOK; then
    log "context ${CONTEXT_TOKENS:-unread}: tick webhook set, each run is a fresh session, no /compact"
  else
    log "context ${CONTEXT_TOKENS:-unread}: would send /compact to $THREAD at $COMPACT_AT or more, if no turn is active and none was sent in the last ${COMPACT_COOLDOWN}s"
  fi
  exit 0
fi

# ── Ask ──────────────────────────────────────────────────────────────────────
# Every role is asked even if one fails: a role that answered wake: true has its
# acknowledgement clock running and needs its tick, whatever happened to the other.
WAKE_ANY=false
REASONS=""
ASK_ERR=""
# A thread that holds no lease is told so by loop-state: a quiet answer of primary_alive (a exhosta
# standby while the primary lives) or not_holder. NON_HOLDER is true when at least one role answered
# and every answer that came was one of those (example_conf#1279); a wake answer (failover,
# standby_cadence, drain, reclaim) or any other reason makes the thread a holder for this run's purposes.
ANSWERED=0
HOLDER_SEEN=false
# A role answered wake: true for a failover or a drain: the standby is about to serve (example_conf#1556).
STANDBY_WAKE=false
# A role answered wake: true for a reclaim: the primary takes the lease back and is never skipped for a queued tick
# (example_conf#1747).
RECLAIM_WAKE=false
mkdir -p "$STATE_DIR"
# post_check ROLE BODY: one POST, the HTTP code in $CODE and the answer in answer.<role>.json.
post_check() {
  curl -sS --max-time 30 -X POST "$URL/wake/check" -H @"$WORK/auth.hdr" \
    -H 'Content-Type: application/json' --data-binary @"$2" \
    -o "$WORK/answer.$1.json" -w '%{http_code}' 2>"$WORK/curl.err"
}

# settle_reason_is_safe REASON: 0 only for bookkeeping reasons that a quiet tick may settle in script
# (config#2467): changed:<list> where every item is slot_started or slot_awaiting_ci. Anything else wakes the model.
settle_reason_is_safe() {
  python3 - "$1" <<'PY'
import sys
SAFE_CHANGES = {"slot_started", "slot_awaiting_ci"}
reason = sys.argv[1]
if not reason.startswith("changed:"):
    sys.exit(1)
items = reason[len("changed:"):].split(",")
sys.exit(0 if all(item in SAFE_CHANGES for item in items) else 1)
PY
}

# settle_wake ROLE REASON: the second post of a wake that loop-state opened (config#2467). It carries
# settled_in_script and must come back settling that same wake (settled:REASON, wake: false, recorded). Only
# then is the role's saved answer replaced; any other outcome returns non-zero and the wake stays open.
settle_wake() {
  local role="$1" reason="$2" CODE
  python3 - "$WORK/body.$role.json" "$WORK/settle.$role.json" <<'PY' || return 1
import json, sys
body = json.load(open(sys.argv[1]))
body["settled_in_script"] = True
json.dump(body, open(sys.argv[2], "w"))
PY
  (umask 077 && printf 'Authorization: Bearer %s\n' "$(head -n1 "$TOKEN_DIR/$role.token" | tr -d '[:space:]')" >"$WORK/auth.hdr")
  if ! CODE=$(post_check "$role" "$WORK/settle.$role.json"); then
    rm -f "$WORK/auth.hdr"
    return 1
  fi
  rm -f "$WORK/auth.hdr"
  [[ "$CODE" == 2* ]] || return 1
  python3 - "$WORK" "$role" "$reason" <<'PY'
import json, os, sys
work, role, reason = sys.argv[1:4]
answer = json.load(open(os.path.join(work, f"answer.{role}.json")))
if answer.get("wake") is not False or answer.get("reason") != f"settled:{reason}" or answer.get("recorded") is not True:
    sys.exit(1)
path = os.path.join(work, f"saved.{role}.json")
saved = json.load(open(path))
saved["answer"] = answer
json.dump(saved, open(path, "w"), indent=1)
PY
}

# post_webhook REASONS: POST the tick webhook, the HTTP code in $CODE. The URL goes from the file into a
# mode-600 curl config, so it is on no command line, and curl's stderr is dropped: nothing here prints it.
post_webhook() {
  local url
  python3 - "$WORK/hook.body.json" "$HOST" "$1" <<'PY' || return 1
import json, sys
json.dump({"source": "loop-wake", "host": sys.argv[2], "reason": sys.argv[3]}, open(sys.argv[1], "w"))
PY
  url=$(head -n1 "$HOOK_FILE" | tr -d '[:space:]')
  (umask 077 && printf 'url = "%s"\n' "$url" >"$WORK/hook.cfg")
  curl -sS --max-time 30 -X POST -K "$WORK/hook.cfg" -H 'Content-Type: application/json' \
    --data-binary @"$WORK/hook.body.json" -o /dev/null -w '%{http_code}' 2>/dev/null
  local rc=$?
  rm -f "$WORK/hook.cfg"
  return $rc
}

# thread_run_count: how many runs the thread has had, or nothing when it cannot be read (the T3 server is
# restarting, or a T3 that reports no count). A run the tick webhook starts raises it.
thread_run_count() {
  "$T3" thread show "$THREAD" --messages 0 --json 2>/dev/null | python3 -c '
import json, sys
try:
    n = json.load(sys.stdin)["thread"]["runCount"]
except (ValueError, KeyError, TypeError):
    n = None
print(n if isinstance(n, int) and not isinstance(n, bool) and n >= 0 else "")' 2>/dev/null
}

# await_run BEFORE: 0 once the thread has more runs than BEFORE, 1 when ANSWER_WAIT seconds pass without one.
# The webhook's 2xx is the relay accepting the POST: a T3 server restarting at that moment drops the delivery
# (exhosta, 09:32 AEDT on 23 Nov 2026, the update restart came 1 s after the POST), so the effect is read.
await_run() {
  local before="$1" waited=0 now
  while :; do
    now=$(thread_run_count)
    [[ "$now" =~ ^[0-9]+$ ]] && [ "$now" -gt "$before" ] && return 0
    [ "$waited" -ge "$ANSWER_WAIT" ] && return 1
    sleep "$ANSWER_POLL"
    waited=$((waited + ANSWER_POLL))
  done
}

# ── Failover veto (example_conf#1640) ────────────────────────────────────────
# loop-state answers `failover` from the primary's missed ticks, the old tick time. HSTB booted at 09:27 AEDT on
# 23 Nov 2026 and ticked at 09:30-09:36, and exhosta sent its failover wake at 09:32. On exhosta, before a
# failover answer stands, the run asks the network whether the primary is gone now: `tailscale ping` on its
# tailnet name (the private value EXAMPLE_REPO_TAILNET_HOST_HSTB, the environment or ~/.argus/private/). A pong
# vetoes the failover. The veto lasts FAILOVER_VETO_MAX seconds from the first one (<state>/failover-veto.since),
# so a primary that answers the network but runs no ticks is still failed over from. A name that is not set or a
# tailscale that cannot be run does not block a failover. One ping per run.
# A ping that fails does not stand at once (example_conf#1856, 30 Nov 2026): a HSTB power cycle brings the tailnet
# node back about a minute after HSTC boots, and the wake at 09:53 AEDT came 18 s before the node answered, so the
# failover stood against a primary that was booting. The first failed ping records <state>/failover-unreachable.since
# and holds the failover (quiet, reason failover_unconfirmed, no tick) until FAILOVER_GRACE seconds have passed
# with no answer; a later run still unanswered past that lets the failover stand. A pong clears the record.
# Return codes: 0 vetoed (a pong), 2 held (a failed ping inside the grace), 3 veto expired while
# the primary still answers pings (primary stalled), 1 the failover stands otherwise.
FAILOVER_VETO_MAX="${LOOP_WAKE_FAILOVER_VETO_MAX:-7200}"
FAILOVER_GRACE="${LOOP_WAKE_FAILOVER_GRACE:-1200}"
VETO_FILE="$STATE_DIR/failover-veto.since"
UNREACHABLE_FILE="$STATE_DIR/failover-unreachable.since"
OWNER_THREAD_FILE="$STATE_DIR/owner.thread"
PRIMARY_STALLED="$STATE_DIR/primary-stalled.alerted"
VETO_CHECKED=false
VETO_RESULT=1
FAILOVER_SEEN=false
PRIMARY_STALLED_SEEN=false

# owner_chat_thread: this host's registered owner chat thread id from loop-state's lease_read
# (`owner_threads.<host>`), falling back to <state>/owner.thread only when lease_read is
# unavailable or carries no owner_threads mapping (config#2631, config#2179).
owner_chat_thread() {
  python3 - "$EFFECTIVE" "$HOST" "$OWNER_THREAD_FILE" <<'PY' 2>/dev/null
import json, subprocess, sys
effective, host, path = sys.argv[1:4]
try:
    proc = subprocess.run([sys.executable, effective, "--lease"], capture_output=True, text=True, timeout=30, check=False)
    if proc.returncode == 0:
        threads = json.loads(proc.stdout).get("owner_threads")
        if isinstance(threads, dict):
            entry = threads.get(host)
            print(entry.strip() if isinstance(entry, str) and entry.strip() else "")
            sys.exit(0)
except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
    pass
try:
    print(open(path).read().strip().splitlines()[0].strip())
except (OSError, IndexError):
    print("")
PY
}

# primary_stalled_alert: once per stall incident, alert the owner chat that the HSTB tick
# appears stalled (primary answered pings past FAILOVER_VETO_MAX without a tick while exhosta
# failover is barred). Falls back to LOOP_WAKE_NOTIFY_CMD or brrr-notify when no owner chat is
# registered or t3 thread send fails (config#2179).
primary_stalled_alert() {
  local sydney_now body msg owner_thread rc
  [ -e "$PRIMARY_STALLED" ] && return 0
  sydney_now="$(TZ=Australia/Sydney date '+%H:%M %Z')"
  body="HSTB tick appears stalled: primary answered tailscale pings for over ${FAILOVER_VETO_MAX}s without a tick (detected on $HOST at $sydney_now); exhosta failover is barred by directives, so no exhosta tick was woken."
  msg=$'[tick-report]\n'"CRITICAL: ${body} Recommend: check HSTB loop-wake@direction and the Ops Manager thread (journalctl --user -u loop-wake@direction and ~/.argus/loop-wake/events.log on HSTB)."
  owner_thread=$(owner_chat_thread)
  if [ -n "$owner_thread" ]; then
    if "$T3" thread send "$owner_thread" "$msg" >"$WORK/stalled-send.out" 2>&1; then
      printf '%s owner_chat %s\n' "$(date +%s)" "$owner_thread" >"$PRIMARY_STALLED"
      echo "$(date -u +%FT%TZ) primary stalled alert sent to owner chat $owner_thread" >>"$STATE_DIR/events.log"
      log "primary stalled alert sent to owner chat $owner_thread"
      return 0
    fi
    log "could not send primary stalled alert to owner chat $owner_thread ($(head -n1 "$WORK/stalled-send.out" 2>/dev/null)); falling back to push"
  else
    log "no registered owner chat on $HOST for primary stalled alert; falling back to push"
  fi
  printf '%s push\n' "$(date +%s)" >"$PRIMARY_STALLED"
  if [ -n "${LOOP_WAKE_NOTIFY_CMD:-}" ]; then
    "$LOOP_WAKE_NOTIFY_CMD" error "$body" || log "notify command failed"
    echo "$(date -u +%FT%TZ) primary stalled alert sent (notify cmd)" >>"$STATE_DIR/events.log"
    return 0
  fi
  brrr_push "$body" "HSTB tick stalled" active
  rc=$?
  case "$rc" in
    0) echo "$(date -u +%FT%TZ) primary stalled alert sent (brrr)" >>"$STATE_DIR/events.log" ;;
    2) echo "$(date -u +%FT%TZ) primary stalled alert not pushed (no brrr-notify)" >>"$STATE_DIR/events.log" ;;
    *) echo "$(date -u +%FT%TZ) primary stalled alert failed" >>"$STATE_DIR/events.log" ;;
  esac
  return 0
}

primary_stalled_clear() {
  [ -e "$PRIMARY_STALLED" ] || return 0
  rm -f "$PRIMARY_STALLED"
  echo "$(date -u +%FT%TZ) primary stalled alert cleared" >>"$STATE_DIR/events.log"
  log "primary stalled alert cleared"
}

veto_failover() {
  $VETO_CHECKED && return "$VETO_RESULT"
  VETO_CHECKED=true
  local name ts since now
  name="${EXAMPLE_REPO_TAILNET_HOST_HSTB:-$(head -n1 "$HOME/.argus/private/EXAMPLE_REPO_TAILNET_HOST_HSTB" 2>/dev/null | tr -d '[:space:]')}"
  if [ -z "$name" ]; then
    log "failover not checked: the primary's tailnet name is not set (EXAMPLE_REPO_TAILNET_HOST_HSTB; scripts/private-value.sh --sync writes it)"
    return 1
  fi
  ts="${LOOP_WAKE_TAILSCALE_BIN:-$(command -v tailscale 2>/dev/null)}"
  if [ -z "$ts" ] || [ ! -x "$ts" ]; then
    log "failover not checked: no tailscale on this host"
    return 1
  fi
  now=$(date +%s)
  since=$(head -n1 "$VETO_FILE" 2>/dev/null | tr -d '[:space:]')
  if ! "$ts" ping --c 1 --timeout 5s "$name" >/dev/null 2>&1; then
    rm -f "$VETO_FILE"
    local first
    first=$(head -n1 "$UNREACHABLE_FILE" 2>/dev/null | tr -d '[:space:]')
    if ! [[ "$first" =~ ^[0-9]+$ ]]; then
      first="$now"
      printf '%s\n' "$now" >"$UNREACHABLE_FILE"
    fi
    if [ $((now - first)) -lt "$FAILOVER_GRACE" ]; then
      log "failover held: the primary does not answer a ping yet (first unanswered at $first, grace ${FAILOVER_GRACE}s)"
      echo "$(date -u +%FT%TZ) failover held: the primary does not answer a ping yet (first unanswered at $first)" >>"$STATE_DIR/events.log"
      VETO_RESULT=2
      return 2
    fi
    return 1
  fi
  rm -f "$UNREACHABLE_FILE"
  if [[ "$since" =~ ^[0-9]+$ ]] && [ $((now - since)) -gt "$FAILOVER_VETO_MAX" ]; then
    log "failover veto expired: the primary has answered pings for over ${FAILOVER_VETO_MAX}s without a tick"
    echo "$(date -u +%FT%TZ) failover veto expired (first veto $since)" >>"$STATE_DIR/events.log"
    VETO_RESULT=3
    return 3
  fi
  [[ "$since" =~ ^[0-9]+$ ]] || printf '%s\n' "$now" >"$VETO_FILE"
  VETO_RESULT=0
  return 0
}

for role in "${ROLES[@]}"; do
  (umask 077 && printf 'Authorization: Bearer %s\n' "$(head -n1 "$TOKEN_DIR/$role.token" | tr -d '[:space:]')" >"$WORK/auth.hdr")
  if ! CODE=$(post_check "$role" "$WORK/body.$role.json"); then
    rm -f "$WORK/auth.hdr"
    ASK_ERR="${ASK_ERR:-loop-state unreachable ($role): $(head -n1 "$WORK/curl.err")}"
    continue
  fi
  # A loop-state that predates a field refuses it as an unknown key (HTTP 400,
  # nothing recorded): the weekly fields (argus#862), reserve_percent (example_conf#871)
  # takeable_exempt (argus#1171), host_gates_ok (argus#1167) or settled_in_script (argus#265).
  # Post again without the ones the answer names: the weekly pace then reaches the
  # tick through the saved file, and a deployed server takes the fields.
  if [ "$CODE" = 400 ] && grep -qi 'unrecognized key' "$WORK/answer.$role.json" \
    && DROPPED=$(python3 - "$WORK/body.$role.json" "$WORK/answer.$role.json" <<'PY'
import json, sys
body, answer = json.load(open(sys.argv[1])), open(sys.argv[2]).read()
named = [k for k in ("weekly_used_percent", "weekly_resets_at", "reserve_percent", "takeable_exempt", "host_gates_ok", "settled_in_script") if k in body and k in answer]
if not named:
    sys.exit(1)
for key in named:
    del body[key]
json.dump(body, open(sys.argv[1], "w"))
print(" ".join(named))
PY
    ); then
    log "loop-state does not know $DROPPED yet ($role); posting without"
    if ! CODE=$(post_check "$role" "$WORK/body.$role.json"); then
      rm -f "$WORK/auth.hdr"
      ASK_ERR="${ASK_ERR:-loop-state unreachable ($role): $(head -n1 "$WORK/curl.err")}"
      continue
    fi
  fi
  rm -f "$WORK/auth.hdr"
  if [[ "$CODE" != 2* ]]; then
    ASK_ERR="${ASK_ERR:-loop-state answered HTTP $CODE ($role): $(head -c 200 "$WORK/answer.$role.json" 2>/dev/null)}"
    continue
  fi
  if ! ANSWER=$(python3 - "$WORK" "$role" <<'PY'
import json, os, sys
work, role = sys.argv[1:3]
answer = json.load(open(os.path.join(work, f"answer.{role}.json")))
if not isinstance(answer.get("wake"), bool):
    sys.exit("no wake field")
path = os.path.join(work, f"saved.{role}.json")
saved = json.load(open(path))
saved["answer"] = answer
json.dump(saved, open(path, "w"), indent=1)
print(("wake" if answer["wake"] else "quiet") + "\t" + str(answer.get("reason", "")))
PY
  ); then
    ASK_ERR="${ASK_ERR:-loop-state answered without a wake field ($role): $(head -c 200 "$WORK/answer.$role.json")}"
    continue
  fi
  # config#2467: a routine wake is settled in script only when the tick-prep order needs no model, the reasons are all
  # bookkeeping, and the second post settles the wake the first one opened. Any failure leaves the wake to the model.
  if [[ "$ANSWER" == wake$'\t'* ]] && [ "$PREP_OK" = true ] && [ "$NEEDS_MODEL" = false ]; then
    SETTLE_REASON="${ANSWER#*$'\t'}"
    if settle_reason_is_safe "$SETTLE_REASON"; then
      if settle_wake "$role" "$SETTLE_REASON"; then
        ANSWER=$'quiet\tsettled:'"$SETTLE_REASON"
        log "settled in script ($role): $SETTLE_REASON"
      else
        log "second post did not settle the $role wake ($SETTLE_REASON): waking the model"
      fi
    fi
  fi
  if [ "$HOST" = exhosta ] && [ "$ANSWER" = $'wake\tfailover' ]; then
    FAILOVER_SEEN=true
    VETO_STATUS=0
    veto_failover || VETO_STATUS=$?
    if [ "$VETO_STATUS" -eq 0 ]; then
      python3 - "$WORK/saved.$role.json" <<'PY'
import json, sys
saved = json.load(open(sys.argv[1]))
saved["answer"] = {**saved["answer"], "wake": False, "reason": "primary_alive", "vetoed_failover": True}
json.dump(saved, open(sys.argv[1], "w"), indent=1)
PY
      ANSWER=$'quiet\tprimary_alive'
      log "failover vetoed ($role): the primary answers a tailscale ping"
      echo "$(date -u +%FT%TZ) failover vetoed ($role): the primary answers a tailscale ping" >>"$STATE_DIR/events.log"
    elif [ "$VETO_STATUS" -eq 2 ]; then
      python3 - "$WORK/saved.$role.json" <<'PY'
import json, sys
saved = json.load(open(sys.argv[1]))
saved["answer"] = {**saved["answer"], "wake": False, "reason": "failover_unconfirmed", "failover_held": True}
json.dump(saved, open(sys.argv[1], "w"), indent=1)
PY
      ANSWER=$'quiet\tfailover_unconfirmed'
    elif $FAILOVER_BARRED; then
      python3 - "$WORK/saved.$role.json" <<'PY'
import json, sys
saved = json.load(open(sys.argv[1]))
saved["answer"] = {**saved["answer"], "wake": False, "reason": "failover_barred", "failover_barred": True}
json.dump(saved, open(sys.argv[1], "w"), indent=1)
PY
      ANSWER=$'quiet\tfailover_barred'
      log "failover barred ($role): exhosta failover is barred by directives"
      echo "$(date -u +%FT%TZ) failover barred ($role): exhosta failover is barred by directives" >>"$STATE_DIR/events.log"
      [ "$VETO_STATUS" -eq 3 ] && PRIMARY_STALLED_SEEN=true
    fi
  fi
  mv "$WORK/saved.$role.json" "$STATE_DIR/$role.json"
  [ "${ANSWER%%$'\t'*}" = wake ] && WAKE_ANY=true
  case "$ANSWER" in
    $'wake\tfailover'|$'wake\tdrain') STANDBY_WAKE=true ;;
    $'wake\treclaim') RECLAIM_WAKE=true ;;
  esac
  ANSWERED=$((ANSWERED + 1))
  case "$ANSWER" in
    $'quiet\tprimary_alive'|$'quiet\tnot_holder'|$'quiet\tfailover_unconfirmed'|$'quiet\tfailover_barred') ;;
    *) HOLDER_SEEN=true ;;
  esac
  REASONS="${REASONS:+$REASONS; }$role: ${ANSWER#*$'\t'}"
done

# Veto expired while exhosta failover is barred: alert the owner chat once per incident (config#2179).
$PRIMARY_STALLED_SEEN && primary_stalled_alert

# No failover answer this run: the veto's clock starts over and any stall alert clears.
if [ "$ANSWERED" -gt 0 ] && ! $FAILOVER_SEEN; then
  rm -f "$VETO_FILE" "$UNREACHABLE_FILE"
  primary_stalled_clear
fi

# A role's /wake/check answered: loop-state is reachable with good tokens (example_conf#1622).
[ "$ANSWERED" -gt 0 ] && dead_tick_clear

# The work order is saved before any wake, so the tick it wakes finds it.
if [ -n "$WAVE_NOW" ]; then
  cp "$WORK/work-order.json" "$STATE_DIR/work-order.json.tmp" && mv "$STATE_DIR/work-order.json.tmp" "$STATE_DIR/work-order.json" \
    || PREP_ERR="tick-prep: could not save the work order in $STATE_DIR"
fi
NON_HOLDER=false
[ "$ANSWERED" -gt 0 ] && ! $HOLDER_SEEN && NON_HOLDER=true
# The routine work belongs to the thread that holds the lease: a non-holder is not ticked for it, and
# the order stays unhanded so the holder's next tick reads it (example_conf#1279).
PREP_HELD_BACK=false
if [ "$NEEDS_MODEL" = true ] && $NON_HOLDER; then
  PREP_HELD_BACK=true
  log "tick-prep needs the model ($PREP_REASONS) but $THREAD holds no lease: no tick"
elif [ "$NEEDS_MODEL" = true ]; then
  WAKE_ANY=true
  REASONS="${REASONS:+$REASONS; }tick-prep: $PREP_REASONS"
fi

# ── Standby thread ───────────────────────────────────────────────────────────
# ensure_standby_thread: keep the thread direction.thread names while it is live, else bring back today's
# `Aquila 🏠 <D Mon>` or create it (envs/homelab/scripts/t3-open-thread.sh does the T3 side, example_conf#1556).
# THREAD becomes the chosen id and the file follows; PROMPT_DELIVERED is true when the helper created the
# thread, whose first message is the tick prompt. A failure is the run's error, not a stop: the tick still
# goes to the thread the file named, as it did before this step.
THREAD_SWITCHED=false
PROMPT_DELIVERED=false
ensure_standby_thread() {
  local title line verb id
  title="Aquila 🏠 $(TZ=Australia/Sydney LC_ALL=C date '+%-d %b')"
  printf '%s' "$PROMPT" >"$WORK/tick-prompt.txt"
  if ! line=$("$OPEN_THREAD" --project "$STANDBY_PROJECT" --title "$title" --prompt-file "$WORK/tick-prompt.txt" \
      --keep-thread "$THREAD" --reuse --label loop-wake 2>"$WORK/open-thread.err"); then
    ASK_ERR="${ASK_ERR:-standby thread: could not find or create \"$title\": $(head -n1 "$WORK/open-thread.err")}"
    return 0
  fi
  IFS=$'\t' read -r verb _ id <<<"$line"
  case "$verb" in live|reused|created) ;; *) verb="" ;; esac
  if [ -z "$verb" ] || [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    ASK_ERR="${ASK_ERR:-standby thread: unreadable answer for \"$title\": $(printf '%s' "$line" | head -c 200)}"
    return 0
  fi
  [ "$verb" = created ] && PROMPT_DELIVERED=true
  if [ "$id" != "$THREAD" ]; then
    printf '%s\n' "$id" >"$THREAD_FILE.tmp" && mv "$THREAD_FILE.tmp" "$THREAD_FILE" \
      || { ASK_ERR="${ASK_ERR:-standby thread: could not write $THREAD_FILE}"; return 0; }
    echo "$(date -u +%FT%TZ) standby thread $verb $id (was $THREAD): $title" >>"$STATE_DIR/events.log"
    log "standby thread $verb: $id (\"$title\", was $THREAD)"
    THREAD="$id"
    THREAD_SWITCHED=true
  fi
}

# Only a wake the standby serves (failover or drain), on exhosta, that will go to a thread: no webhook run and
# no tick already queued. The tick-prep reasons and the other loop-state ones never get here.
if [ "$HOST" = exhosta ] && $STANDBY_WAKE && $WAKE_ANY && ! $WEBHOOK && ! $TICK_QUEUED; then
  ensure_standby_thread
fi

# ── Compact ──────────────────────────────────────────────────────────────────
# The last /compact is the epoch second in COMPACT_STATE; a missing or unreadable file is
# "never", so a lost state file costs one extra compaction at most.
# Three more reasons not to send (example_conf#1279): the thread holds no lease; the transcript's last
# compaction has no request after it, so the figure is the one from before the compaction; or the figure
# was taken before the last /compact this script sent, so the compaction has not shown in it yet.
compact_due() {
  [ -n "$CONTEXT_TOKENS" ] && [ "$CONTEXT_TOKENS" -ge "$COMPACT_AT" ] || return 1
  if $NON_HOLDER; then
    log "context $CONTEXT_TOKENS: $THREAD holds no lease, no /compact"
    return 1
  fi
  if [ "$CONTEXT_PENDING" = pending ]; then
    log "context $CONTEXT_TOKENS: no request since the last compaction, the figure is from before it, no /compact"
    return 1
  fi
  local last
  last=$(head -n1 "$COMPACT_STATE" 2>/dev/null | tr -d '[:space:]')
  [[ "$last" =~ ^[0-9]+$ ]] || return 0
  if [[ "$CONTEXT_AT" =~ ^[0-9]+$ ]] && [ "$CONTEXT_AT" -le "$last" ]; then
    log "context $CONTEXT_TOKENS: read before the last /compact was sent, no /compact until a newer request"
    return 1
  fi
  [ $(( $(date +%s) - last )) -ge "$COMPACT_COOLDOWN" ]
}

# A webhook tick is a fresh session each run (example_conf#1537): nothing to compact.
# A thread just switched to has not run a turn the figure could describe (example_conf#1556).
if ! $WEBHOOK && ! $THREAD_SWITCHED && compact_due; then
  # idle: no active run on the thread. T3 would queue the message behind a turn anyway, but
  # a compaction queued behind a long turn would land after the context had grown further.
  if ! "$T3" thread show "$THREAD" --messages 0 --json >"$WORK/show.json" 2>"$WORK/show.err"; then
    ASK_ERR="${ASK_ERR:-compact: t3 could not read $THREAD at $CONTEXT_TOKENS context tokens: $(head -n1 "$WORK/show.err")}"
  elif ! IDLE=$(python3 -c '
import json, sys
t = json.load(open(sys.argv[1]))["thread"]
print("idle" if t.get("activeRunId") is None and t.get("status") != "running" else "busy")' "$WORK/show.json" 2>/dev/null); then
    ASK_ERR="${ASK_ERR:-compact: t3 thread show for $THREAD did not return a thread state}"
  elif [ "$IDLE" = busy ]; then
    log "context $CONTEXT_TOKENS: a turn is active on $THREAD, no /compact this run"
  elif "$T3" thread send "$THREAD" /compact >"$WORK/compact.out" 2>&1; then
    date +%s >"$COMPACT_STATE"
    echo "$(date -u +%FT%TZ) compact sent $THREAD at $CONTEXT_TOKENS context tokens" >>"$STATE_DIR/events.log"
    log "sent /compact to $THREAD at $CONTEXT_TOKENS context tokens"
  else
    ASK_ERR="${ASK_ERR:-compact: t3 could not send /compact to $THREAD at $CONTEXT_TOKENS context tokens: $(head -n1 "$WORK/compact.out")}"
  fi
fi

# ── Wake ─────────────────────────────────────────────────────────────────────
ASK_ERR="${ASK_ERR:-$PREP_ERR}"
HOLD_TICK=$TICK_QUEUED
if $WAKE_ANY && $TICK_QUEUED && $RECLAIM_WAKE; then
  HOLD_TICK=false
  log "reclaim wake on $THREAD: sent although a tick is queued"
fi
if $WAKE_ANY && $HOLD_TICK; then
  tick_wake_merge
  echo "$(date -u +%FT%TZ) tick skipped: one queued on $THREAD ($REASONS)" >>"$STATE_DIR/events.log"
  log "tick skipped: one queued on $THREAD ($REASONS)"
elif $WAKE_ANY && $WEBHOOK; then
  RUNS_BEFORE=$(thread_run_count)
  CODE=$(post_webhook "$REASONS") || fail "the tick webhook could not be reached ($REASONS)"
  [[ "$CODE" == 2* ]] || fail "the tick webhook answered http=$CODE ($REASONS)"
  date +%s >"$TICK_STATE"
  tick_wake_mark_queued
  echo "$(date -u +%FT%TZ) tick sent webhook ($REASONS)" >>"$STATE_DIR/events.log"
  dead_tick_clear
  log "webhook posted http=$CODE: $REASONS"
  # A thread whose run count could not be read before the POST is not checked (the old behaviour).
  if [[ "$RUNS_BEFORE" =~ ^[0-9]+$ ]]; then
    if await_run "$RUNS_BEFORE"; then
      wake_unanswered_clear
    else
      log "no run started on $THREAD after the webhook: posting once more"
      echo "$(date -u +%FT%TZ) webhook re-posted: no run started on $THREAD ($REASONS)" >>"$STATE_DIR/events.log"
      if CODE=$(post_webhook "$REASONS") && [[ "$CODE" == 2* ]] && await_run "$RUNS_BEFORE"; then
        wake_unanswered_clear
      else
        # Leave no record of a tick that never started, so the next poll posts again.
        rm -f "$TICK_STATE" "$TICK_WAKE_QUEUED_FILE"
        wake_unanswered_alert "$REASONS"
      fi
    fi
  fi
elif $WAKE_ANY; then
  # A thread the standby step created was launched with the tick prompt as its first message.
  $PROMPT_DELIVERED || "$T3" thread send "$THREAD" "$PROMPT" >"$WORK/t3.out" 2>&1 \
    || fail "t3 could not send the tick to $THREAD ($REASONS): $(head -n1 "$WORK/t3.out")"
  date +%s >"$TICK_STATE"
  tick_wake_mark_queued
  echo "$(date -u +%FT%TZ) tick sent $THREAD ($REASONS)" >>"$STATE_DIR/events.log"
  dead_tick_clear
  log "woke $THREAD: $REASONS"
elif [ -z "$ASK_ERR" ]; then
  log "no wake: $REASONS"
fi

# A tick that is queued or running may be stuck behind a prompt or a hung turn (example_conf#1747); the check runs
# on a quiet poll too. With no tick outstanding an earlier incident is over.
if $TICK_QUEUED; then
  tick_stuck_check
else
  tick_stuck_clear
fi

# The order has gone out (with the wake, or there was nothing in it that needed one): the
# next run lists issues filed from now on.
if [ -n "$WAVE_NOW" ] && [ -z "$PREP_ERR" ] && ! $PREP_HELD_BACK; then
  printf '%s\n' "$WAVE_NOW" >"$STATE_DIR/wave-check.since"
  # The repos whose trunk health fails or is on a soft pause right now, with the HEALTH line: the next tick-prep marks a fail
  # it finds on that same line as not new and does not wake the thread for it again (example_conf#1275).
  # An order with no trunk_health list (the step did not run or failed) leaves the record as it is.
  python3 - "$STATE_DIR/work-order.json" "$STATE_DIR/trunk-health.seen" <<'PY' || log "could not record the trunk health fails in $STATE_DIR/trunk-health.seen"
import json, os, sys
order = json.load(open(sys.argv[1]))
health = order.get("trunk_health")
if isinstance(health, list):
    seen = {e["repo"]: e["line"] for e in health if isinstance(e, dict) and e.get("verdict") in ("fail", "soft")}
    temp = sys.argv[2] + ".tmp"
    with os.fdopen(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as handle:
        json.dump(seen, handle, sort_keys=True)
    os.replace(temp, sys.argv[2])
PY
  # What the order woke the model for: the link problem, and when a hygiene wake went out. An order without
  # a link entry (an older tick-prep, a skipped or failed step) leaves that part of the record as it is
  # (example_conf#1276).
  python3 - "$STATE_DIR/work-order.json" "$STATE_DIR/wake.seen" "$WAVE_NOW" <<'PY' || log "could not record the wake in $STATE_DIR/wake.seen"
import json, os, sys
from datetime import datetime, timezone
order = json.load(open(sys.argv[1]))
link = order.get("t3_link")
hygiene_woke = "hygiene_due" in (order.get("reasons") or []) and order.get("needs_model") is True
# A woken tick reads every decision queue line, so each flag with one is handed over, whatever the reason
# that woke it (example_conf#1351). Newest 50 kept.
flags = order.get("flags")
keys = flags.get("decision_queue_keys") if isinstance(flags, dict) else None
followup_keys = [k for k in keys if isinstance(k, str)] if isinstance(keys, list) and order.get("needs_model") is True else []
# A finished awaiting_ci slot wakes the model once per slot and ref; the keys of every finished slot the
# woken order carried are handed over (example_conf#1379). Newest 50 kept.
ci = order.get("awaiting_ci")
ci_done = ci.get("done") if isinstance(ci, dict) else None
ci_keys = [e["key"] for e in ci_done if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(ci_done, list) and order.get("needs_model") is True else []
# A cleared approval park wakes the model once per park; the keys of every one the woken order carried
# are handed over (example_conf#1516). Newest 50 kept.
approvals = order.get("approval_cleared")
approval_rows = approvals.get("cleared") if isinstance(approvals, dict) else None
approval_keys = [e["key"] for e in approval_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(approval_rows, list) and order.get("needs_model") is True else []
# A change in the open high or critical Dependabot alert set wakes the model once per set: the key of the
# summary entry the woken order carried is handed over (example_conf#1662, #1894). Newest 50 kept.
alerts = order.get("security_alerts")
alert_rows = alerts.get("alerts") if isinstance(alerts, dict) else None
alert_keys = [e["key"] for e in alert_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(alert_rows, list) and order.get("needs_model") is True else []
# A failed worker wakes the model once per thread and failure; the keys of every failure the woken order
# carried are handed over (example_conf#1655). Newest 50 kept.
failures = order.get("worker_failed")
failure_rows = failures.get("failed") if isinstance(failures, dict) else None
failure_keys = [e["key"] for e in failure_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(failure_rows, list) and order.get("needs_model") is True else []
# An idle running worker wakes the model once per thread and last turn end; the keys of every one the woken
# order carried are handed over (example_conf#1910). Newest 50 kept.
idle = order.get("worker_idle")
idle_rows = idle.get("idle") if isinstance(idle, dict) else None
idle_keys = [e["key"] for e in idle_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(idle_rows, list) and order.get("needs_model") is True else []
# A new promotion card (a flag raised on a repo with no flag at the last pass, so one raised after the earlier
# card was withdrawn too) wakes the model once per repo, SHA and raise time; the keys of every new card the woken
# order carried are handed over (config#2474). Newest 50 kept.
card_rows = flags.get("open") if isinstance(flags, dict) else None
card_keys = [e["key"] for e in card_rows if isinstance(e, dict) and e.get("card_kind") == "new" and isinstance(e.get("key"), str)] \
    if isinstance(card_rows, list) and order.get("needs_model") is True else []
# A queued promotion waiting over 30 minutes wakes the model once per repo and SHA (config#1518); the keys
# of every stuck entry the woken order carried are handed over. Newest 50 kept.
queued_rows = flags.get("queued") if isinstance(flags, dict) else None
queued_keys = [e["key"] for e in queued_rows if isinstance(e, dict) and e.get("new") is True and isinstance(e.get("key"), str)] \
    if isinstance(queued_rows, list) and order.get("needs_model") is True else []
# A listed unflagged repo wakes the model once per repo and SHA; the keys of every one the woken order
# carried are handed over (example_conf#1428). Newest 50 kept.
unflagged = order.get("unflagged")
unflagged_rows = unflagged.get("repos") if isinstance(unflagged, dict) else None
unflagged_keys = [e["key"] for e in unflagged_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(unflagged_rows, list) and order.get("needs_model") is True else []
# A stale promotion flag wakes the model once per repo, flag SHA and head SHA; the keys of every one the woken
# order carried are handed over (example_conf#1985). Newest 50 kept.
stale = order.get("stale_flag")
stale_rows = stale.get("repos") if isinstance(stale, dict) else None
stale_keys = [e["key"] for e in stale_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(stale_rows, list) and order.get("needs_model") is True else []
# An answered hygiene batch wakes the model once per batch and answer; the keys of every one the woken order
# carried are handed over (example_conf#1824). Newest 50 kept.
hygiene = order.get("hygiene_answered")
hygiene_rows = hygiene.get("batches") if isinstance(hygiene, dict) else None
hygiene_answer_keys = [e["key"] for e in hygiene_rows if isinstance(e, dict) and isinstance(e.get("key"), str)] \
    if isinstance(hygiene_rows, list) and order.get("needs_model") is True else []
# A due overnight entry wakes the model once per Sydney day; its key and the pass time are handed over
# (example_conf#1510). The pass time is where the next day's stars and capture files start. Newest 50 kept.
overnight = order.get("overnight")
overnight_key = overnight["key"] if isinstance(overnight, dict) and overnight.get("due") is True \
    and isinstance(overnight.get("key"), str) and order.get("needs_model") is True else None
if (isinstance(link, dict) and "ok" in link) or hygiene_woke or followup_keys or ci_keys or approval_keys or alert_keys or failure_keys or idle_keys or card_keys or queued_keys or unflagged_keys or stale_keys or hygiene_answer_keys or overnight_key:
    try:
        seen = json.load(open(sys.argv[2]))
        if not isinstance(seen, dict):
            seen = {}
    except (OSError, ValueError):
        seen = {}
    if isinstance(link, dict) and "ok" in link:
        seen["t3_link"] = link.get("problem")
    if hygiene_woke:
        seen["hygiene_woke_at"] = sys.argv[3]
        # One `hygiene due` line per hygiene wake, so a missed pass can be explained (example_conf#1445).
        # The matching `hygiene started` line is the orchestrator's, written when it starts the child.
        state_dir = os.path.dirname(sys.argv[2])
        try:
            last = open(os.path.join(state_dir, "hygiene.last")).read().strip() or "never"
        except OSError:
            last = "never"
        try:
            with open(os.path.join(state_dir, "events.log"), "a") as events:
                events.write("{} hygiene due (last run {})\n".format(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), last))
        except OSError as exc:
            print("could not log hygiene due: {}".format(exc), file=sys.stderr)
    if followup_keys:
        handed = seen.get("promoted_followup")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["promoted_followup"] = (handed + [k for k in followup_keys if k not in handed])[-50:]
    if ci_keys:
        handed = seen.get("awaiting_ci_done")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["awaiting_ci_done"] = (handed + [k for k in ci_keys if k not in handed])[-50:]
    if approval_keys:
        handed = seen.get("approval_cleared")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["approval_cleared"] = (handed + [k for k in approval_keys if k not in handed])[-50:]
    if alert_keys:
        handed = seen.get("security_alerts")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["security_alerts"] = (handed + [k for k in alert_keys if k not in handed])[-50:]
    if failure_keys:
        handed = seen.get("worker_failed")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["worker_failed"] = (handed + [k for k in failure_keys if k not in handed])[-50:]
    if idle_keys:
        handed = seen.get("worker_idle")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["worker_idle"] = (handed + [k for k in idle_keys if k not in handed])[-50:]
    if card_keys:
        handed = seen.get("flag_new")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["flag_new"] = (handed + [k for k in card_keys if k not in handed])[-50:]
    if queued_keys:
        handed = seen.get("promotion_queued")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["promotion_queued"] = (handed + [k for k in queued_keys if k not in handed])[-50:]
    if unflagged_keys:
        handed = seen.get("unflagged")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["unflagged"] = (handed + [k for k in unflagged_keys if k not in handed])[-50:]
    if stale_keys:
        handed = seen.get("stale_flag")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["stale_flag"] = (handed + [k for k in stale_keys if k not in handed])[-50:]
    if hygiene_answer_keys:
        handed = seen.get("hygiene_answered")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["hygiene_answered"] = (handed + [k for k in hygiene_answer_keys if k not in handed])[-50:]
    if overnight_key:
        handed = seen.get("overnight")
        handed = [k for k in handed if isinstance(k, str)] if isinstance(handed, list) else []
        seen["overnight"] = (handed + [k for k in [overnight_key] if k not in handed])[-50:]
        seen["overnight_at"] = sys.argv[3]
    temp = sys.argv[2] + ".tmp"
    with os.fdopen(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as handle:
        json.dump(seen, handle, sort_keys=True)
    os.replace(temp, sys.argv[2])
PY
  # The same key goes to the record both hosts see, so a date this host's tick reviews is not reviewed again by
  # the other host's tick after a failover or a reclaim (example_conf#1510). A failure leaves wake.seen as the
  # guard on this host.
  OVERNIGHT_KEY=$(python3 -c '
import json, sys
order = json.load(open(sys.argv[1]))
entry = order.get("overnight")
if isinstance(entry, dict) and entry.get("due") is True and order.get("needs_model") is True and isinstance(entry.get("key"), str):
    print(entry["key"])
' "$STATE_DIR/work-order.json" 2>/dev/null || true)
  if [ -n "$OVERNIGHT_KEY" ]; then
    python3 "$REPO_ROOT/hooks/overnight_seen.py" add --host "$HOST" "$OVERNIGHT_KEY" \
      || log "could not record '$OVERNIGHT_KEY' in the shared overnight record"
  fi
fi

[ -z "$ASK_ERR" ] || fail "$ASK_ERR"

if [ -e "$FAILING" ]; then
  log "recovered (failing since $(head -n1 "$FAILING" | head -c 20))"
  rm -f "$FAILING"
fi
exit 0
