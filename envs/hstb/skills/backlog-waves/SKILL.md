---
name: backlog-waves
description: >
  Answer what to work on next from the rolling-wave Argus Ecosystem Backlog (wave:* and
  mode:* labels) and keep wave labels true. Use for "what should I work on next", "what's
  takeable", "which wave are we on", "what's blocking the current wave", "is the backlog
  still accurate", "cut the next wave", or placing an issue in a wave.
---

# Backlog Waves

The Argus Ecosystem Backlog is run as a sequence of **scope-boxed, numbered rolling waves**
([argus ADR-011](https://github.com/deanjstone/argus/blob/main/docs/decisions/adr-011-rolling-wave-backlog.md)).
Near-term work is planned in detail and far-term work coarsely, and each wave is refined as it
approaches. This skill answers "what is takeable right now", keeps the `wave:*` labels
honest, and proposes the next wave once the old Next has been promoted. It is permanent: the method has no end state.

It answers ordering questions, not inventory ones: plain issue lookup and search ("what's open in budget", "find issues about X") is the `issues` skill.

**This skill navigates. It does not execute.** It reports and proposes, then stops — you pick,
then invoke `/wayfinder`, `/tdd`, or work the issue directly. It never claims an issue,
never starts an agent, and never moves or closes an issue without explicit approval.

## The method

| Wave label | Meaning |
|---|---|
| `wave:w<n>` — lowest with open issues | **Current.** Being worked, in dependency order. W1 is a capped **Now** list: at most `w1_cap` (directives key, 20 to start) **actionable** issues, meaning unblocked, not a map child and no `Not before:` still ahead (example_conf#1398). |
| `wave:w<n>` — second lowest with open issues | **Next.** Planned and gated, not started. |
| `wave:later` | Everything else, deliberately unordered. A session may file straight into `wave:w1`, `wave:w2` or `wave:later`, with a one-line reason as the issue's first comment, and the orchestrator validates each new filing on its tick and changes the wave where it disagrees (example_conf#1197). With no reason to choose, new issues in every repo, example_conf included, are filed here and the daily label sweep places each new one in W1, W2 or Later once (example_conf#629, example_conf#1400). |
| a child of a `wayfinder:map` | Takes the map's wave, whatever it was filed with (example_conf#1399). The daily label sweep adds the map's `wave:*` label, removes the child's others and comments the correction; a map with two wave labels is skipped until the conflict is settled. A map counts once: `board.py open` and `next` list it as one line, "(n open / m takeable children)", and show the children only under `board.py open --expand <map>`. The AFK queue (`queue --takeable --ranked`) still lists each takeable child, ordered by `map_order`. |
| `wave:held` | Parked on owner hold (all of budget and example_app_9 since 2026-10-14). **Never takeable**: never Current or Next, never proposed by `cut-next`, never picked by the AFK loop. Only the owner moves an issue out of it. |

The helper shows these as `W1`, `Later`, `Held`. Closed history, including the
retired `old-W*` chart, stays on the frozen `projects/2` board and is not read.

- At most two waves are detailed at any time: Current and Next.
- Each wave has a **name**, kept in `waves.json` beside this file. Waves have no goal, exit
  criteria or closing review (dropped 2026-10-07). **W1 alone has a size cap again**
  (example_conf#1398, owner's wave map; the 2026-10-16 removal of the size cap is superseded for W1, and
  W2 and later stay uncapped): `w1_cap` actionable issues. The orchestrator's wave check moves a
  new `wave:w1` filing past the cap to `wave:w2` with a one-line comment (a `type:bug`,
  `steer:next` or incident issue stays), and tops W1 up from W2 when it falls below the cap: the
  oldest actionable W2 issues, at most 5 a pass, paced at 1 a second. `tick-prep.py`'s
  `wave_check` computes both (`cap`, `over_cap`, `topup`; `docs/reference/tick-charter/work-order.md`).
  A sweep or a hand placement is not capped; only the wave check enforces it.
- A wave advances on its own: when Current's last issue closes, Next becomes Current. Then
  `cut-next` proposes a new Next.
- Gates are GitHub's **native issue dependencies** (`blockedBy`/`blocking`), which work across
  repos.

### Placement rules (owner, 22 Nov 2026 ~06:30 AEDT)

- A floating non-bug `wave:w1` issue moves to `wave:w2`.
- A `type:bug` issue stays in `wave:w1`.
- A `wayfinder:map` child takes the map's wave, whatever it was filed with ([example_conf#1399](https://github.com/acme-org/example_conf/issues/1399)).

## Constants

| | |
|---|---|
| Wave labels | `wave:w1`, `wave:w2`, `wave:w3`, `wave:later`, `wave:held` — exactly one per open issue |
| Mode labels | `mode:afk`, `mode:hitl` — exactly one per open issue, set by the `todo` skill at filing. `mode:both` is retired and deleted (example_conf#595, #604): a stray one reads as no mode |
| Type labels | `type:bug`, `type:feat`, `type:docs`, `type:chore`, `type:refactor`, `type:test`, `type:ci`, `type:perf`, `type:build`, `type:security`, `type:revert` — exactly one per issue, set by the `todo` skill at filing; waived on `wayfinder:map`, grilling, research and prototype tickets, required on `wayfinder:task`. Not an ordering field: wave stays the only one. A missing one is a sweep warning |
| Scope | The 23 repos `hooks/backlog-labels.py repos` prints: non-archived, non-fork `deanjstone` repos minus example_app_11, example_app_2 and example_app_10, plus example_app_9. Issues only, never PRs |
| Wave metadata | `waves.json` — per wave: `name`; plus `defaults.stale_later_days` (90) |
| Source of truth | the labels. Taxonomy and data moves: `hooks/backlog-labels.py` in example_conf |

Labels were added to every in-scope repo and backfilled from project board
`deanjstone/projects/2` on 2026-10-14 (example_conf#566). The board was closed at the cutover
(example_conf#574) and is never read or written; it keeps the closed-issue history.

Grouping inside a wave uses native sub-issues (the issue's parent).

`carryover-signal.sh` gates on the same native dependencies and reads the same labels, so the
SessionStart signal and this skill agree about what is blocked.

## Reading the backlog

Always go through the helper:

```bash
python3 ~/.claude/skills/backlog-waves/scripts/board.py <dump|open|next|drift|cut-next>
python3 ~/.claude/skills/backlog-waves/scripts/board.py open --expand <map>   # e.g. example_conf#1397
```

`dump` lists every open issue. `open` folds each map's children into the map's own line, so a
map is one unit in a wave's count; `--expand` lists that map and its children, one row each.

It reads every open in-scope issue through `hooks/backlog-labels.py rows` (one GraphQL issue
search, a few points a page) and emits short rows. Every mode is read-only; the only writes this
skill describes are the `assign` commands below, done by hand after approval.

For an ad-hoc look, GitHub's label search works too:
`gh search issues --owner deanjstone --owner acme-org --state open --label wave:w1 --label mode:afk`.

---

## Mode: `next` (default)

```bash
python3 ~/.claude/skills/backlog-waves/scripts/board.py next
```

Takeable = the **Current** wave (lowest-numbered `W<n>` with an open issue, compared
numerically, so `W10` follows `W9`), minus anything with an open native blocker. A map is one
entry, takeable while it has a child with no open blocker. `Later`
and `Held` never count as Current. Next, `Later` and `Held` are reported as
hidden counts only — that hiding is the method's point, not a limitation to work around.

Each takeable row ends `[mode: AFK|HITL|unset]`, from the issue's `mode:*` label. An
orchestrated session (the AFK backlog loop, or a T3 thread an orchestrator launched) reads it
as the `todo` skill defines it:

| Mode | Orchestrated session |
|---|---|
| `AFK` | Takes it. |
| `HITL` | Skips it unless the owner is present. |
| `unset` | Treat as `HITL`. No `mode:*` label, or more than one. |

Present the helper's output largely as-is. Two things to say in your own words:

- **If the wave is stalled** — open issues, none takeable — name the gating issues and say the
  wave cannot advance until they close.
- **Never quietly look past the Current wave.** If the user wants Next or `Later`, that is their
  decision to state; surface the hidden counts and let them ask.

Stop there. Do not offer to start work unless the user asks.

---

## Mode: `drift`

Reconciles the labels against reality and against ADR-011's rules.

```bash
python3 ~/.claude/skills/backlog-waves/scripts/board.py drift
```

| Class | Meaning |
|---|---|
| Open, no `wave:*` label | Missed intake. The daily label sweep sets `wave:later`. |
| Conflicting wave labels | More than one `wave:*` label. Readers take the least takeable until it is settled. Keep one. |
| No single `mode:*` label | Missing or doubled mode. Set one; never guess it. |
| Stale in `Later` | Open `Later` items not updated for 90+ days. Close as stale with a comment, or keep explicitly. |
| Held | Counted only. Not checked, not proposed. |

The helper reads every open issue in scope, so there is no separate "absent from the board"
check any more.

**Propose, then apply.** Present the discrepancies with a suggested placement for each, get
approval with `AskUserQuestion`, then apply via `assign`. Placing an issue is a sequencing
judgment; a wrong one hides real work.

---

## Mode: `cut-next`

Proposes a new Next wave and the `Later` prune. It makes no writes of any kind — it reads the
labels once and prints.

```bash
python3 ~/.claude/skills/backlog-waves/scripts/board.py cut-next
```

Run it when there is no Next wave: Current's last issue closed, so the old Next was promoted.
While a Next wave exists it says so and cuts nothing, since at most two waves are detailed.
The output has two steps:

1. **Cut a new Next** — the new wave's number and every non-stale `Later` candidate,
   oldest-updated first.
2. **Prune `Later`** — items untouched for 90+ days: close as stale with a comment, or keep.

Then, and only then:

1. Walk each step with the user via `AskUserQuestion` and collect explicit decisions.
2. Add the new Next wave to `waves.json` (name), on a branch + PR in example_conf. If it
   is `W4` or higher, add its label to `labels/labels.yml` (the `wave:` family), run
   `python3 scripts/compose_labels.py` and commit the generated files in the same PR; after
   promotion the owner runs `python3 hooks/backlog-labels.py sync --confirm`.
3. Apply the approved moves via `assign`; close pruned issues with a comment saying why.

---

## Mode: `assign`

Set the wave on one or more issues: add the new `wave:*` label and remove the old one in the
same call, so the issue never carries two.

```bash
gh issue edit <n> -R deanjstone/<repo> --add-label wave:w2 --remove-label wave:later
```

That is the whole write: labels are the only record of the wave.

---

## Out of scope

- **Resolving a decision issue.** Issues in a wave that decide whether other work exists at all
  are human decisions worked through `/wayfinder`; any mass close that follows is deliberate,
  not done by this skill.
- **Claiming, dispatching, or implementing.** See the opening note.
- **Changing the method.** The rules above come from ADR-011. Changing them is a new ADR, not
  an edit here.
