---
name: todo
description: >
  Track deferred work as a GitHub issue. Use for "add a TODO", "TODO:", "log a TODO", "track
  this", "note this for later", or any deferral. Also use proactively when an item is
  deferred mid-task ("we'll come back to", "fix later", "review later", "do this next
  session").
---

# TODO Skill

Creates a GitHub issue as the canonical record. Cross-cutting items with no clear repo go
in `acme-org/argus` (or `acme-org/config` for harness/config work).

---

## Step 1 — Parse the request

Extract from the user's message:

| Field | How to derive |
|---|---|
| **Title** | Short imperative phrase (≤ 8 words). Infer from the user's wording. |
| **Detail** | Expanded context: what needs doing and why. Include file paths or specifics if mentioned. |
| **Urgent** | True if the user says "urgent", "critical", "blocking", "ASAP", or uses `[!]`. |
| **Mode** | Exactly one of `HITL` or `AFK` — see the table below. Always set; never left blank. |

If the title or detail are genuinely unclear, ask with `AskUserQuestion` — one call, both fields.

### Choosing the mode

The mode tells an orchestrated session (the AFK backlog loop, or a T3 thread an orchestrator
launched) whether it can work the issue with nobody watching.

| Mode | Choose it when | An orchestrated session |
|---|---|---|
| **HITL** | The work itself needs the owner: a design or product decision nobody has made yet, a live-system action that needs confirmation (deploying, enabling a service, editing shared remote config, a destructive or non-standard git action), a credential or secret-store write, or physical access to a device. | Skips it unless the owner is present. |
| **AFK** | An agent can take it from start to merged PR under standing authorization: repo-only changes, a decided design, tests that prove it, a standard rebase-merge. | Takes it. |

Pick on the **hardest step**, not the typical one: a single live-system confirmation makes the
issue HITL, never AFK.

**There is no Both mode** — it was retired on 2026-10-14 (example_conf#595) and its label
deleted (#604). When an agent can
do most of the work but one named step needs the owner, file **two** issues:

1. An **AFK** issue for the agent work, up to the checkpoint.
2. A **HITL** issue for the checkpoint itself, natively blocked by the AFK issue (see
   Step 3). Its title names the concrete step ("Deploy X to homelab", "Pick the schema for
   Y"), never "review".

Each gets its own labels. Never file a new `mode:both` issue.

This is not the `ready-for-agent` triage label. That label says an issue is fully specified;
the mode says who must be present. An issue can be AFK and not yet specified, or fully
specified and HITL.

---

## Step 2 — Infer the target GitHub repo

Determine which repo this TODO belongs to.

**Keyword → repo mapping:**

| Keywords / signals | Repo |
|---|---|
| reader, read.example_app_6, knowledge, example_app_6, shell app, stockade | `acme-org/example_app_6` |
| bapp_7, EV tracker | `deanjstone/bapp_7` |
| ios-scripts, scriptable | `deanjstone/example_app_12` |
| app two | `other-org/example_app_2` |
| mcp-memory, memory mcp | `acme-org/argus` |
| homelab, dell | `deanjstone/homelab` |
| example_conf, claude config, skills, hooks, settings | `deanjstone/example_conf` |
| example_ops, dev stack, sysadmin | `acme-org/example_ops` |
| argus, agent-cli, agent-engine, orchestration | `acme-org/argus` |
| No clear signal | current project's repo: `gh repo view --json nameWithOwner -q .nameWithOwner` |

If inference is ambiguous, use `AskUserQuestion`:

```
Question: "Which repo should this issue go in?"
Options: [matched candidates or common repos] + "acme-org/argus (cross-cutting)"
```

If the item is genuinely cross-cutting (spans multiple repos, or is orchestration meta-work
with no single owner), set `$TARGET_REPO` to `acme-org/argus` (or `acme-org/config`
for harness/config work).

Store the resolved repo as `$TARGET_REPO`.

---

## Step 3 — Create GitHub issue

Set `$WAVE_LABEL` first. Choose it: `wave:w1`, `wave:w2` or `wave:later`, and post the reason in one line as the issue's first comment (the map, blocker or incident it serves; example_conf#1197). With no reason to choose, the default stands: `wave:later` in every repo, `deanjstone/example_conf` included (example_conf#1400). The orchestrator validates the choice on its tick.

Set `$TYPE_LABEL` too: the kind of change, from the title's commit type (`fix` is `type:bug`; otherwise `type:feat`, `type:docs`, `type:chore`, `type:refactor`, `type:test`, `type:ci`, `type:perf`, `type:build`, `type:security` or `type:revert`). Exactly one; pick the nearest, never leave it off (example_conf#1294).

Write the body and the wave reason to files first (a quoted heredoc, so the shell leaves backticks and `$` alone), then post both with `--body-file`, never `--body`:

```bash
cat > /tmp/todo-body.md <<'EOF'
<Goal, how it is measured, what must not change and the steps; known causes as hints>
EOF
cat > /tmp/todo-wave.md <<'EOF'
Wave: <reason>
EOF
gh issue create \
  --repo "$TARGET_REPO" \
  --title "<Title>" \
  --label "$WAVE_LABEL" \
  --label mode:<afk|hitl> \
  --label "$TYPE_LABEL" \
  --body-file /tmp/todo-body.md
gh issue comment <number> --repo "$TARGET_REPO" --body-file /tmp/todo-wave.md
```

The wave reason is the issue's first comment. The body carries no `Mode:` or `Wave:` line; the labels are the only metadata.

**The labels are the backlog** (example_conf#566): the filing wave (chosen, with a reason comment; default `wave:later`), the one `mode:*`
label matching Step 1 (`AFK` → `mode:afk`, `HITL` → `mode:hitl`), and the one `type:*` label (`$TYPE_LABEL`). Moving the issue into W1
or W2 is not this skill's job: the daily label sweep judges each new issue once. `Urgent`
(Step 1) is conveyed in the body, not by filing straight into a numbered wave.

If `gh` reports a label as not found, the repo predates the label set or is out of scope.
Do not create it by hand: `python3 ~/.claude/hooks/backlog-labels.py sync --repo "$TARGET_REPO"` prints the plan (a dry run), and the owner approves `--confirm`. File the issue without the missing label meanwhile.
Out-of-scope repos (example_app_11, example_app_2) get no backlog labels; file without them.

For an owner checkpoint (Step 1), create the AFK issue first, then the HITL checkpoint issue,
and gate the checkpoint on the AFK issue with a native dependency (works across repos):

```bash
AFK_ID=$(gh api repos/<o>/<afk-repo>/issues/<afk-n> --jq .id)
echo "{\"issue_id\":$AFK_ID}" | gh api -X POST repos/<o>/<r>/issues/<checkpoint-n>/dependencies/blocked_by --input -
```

`issue_id` is the numeric `.id`, not the issue number (`wayfinder-mechanics` §5).

Capture the returned issue URL as `$ISSUE_URL`.

If the `gh` call fails, report the error to the user with the prepared title and body so nothing is lost; do not write a local `docs/TODO.md`.

---

## Step 4 — Report and stop (normal path)

```
Created issue: **<Title>** · $ISSUE_URL
[Labelled <wave:w1|wave:w2|wave:later>, mode:<mode>, type:<type>]
```

No file write needed. Done.

---

## Closeout

When a `/todo`-created issue is later closed, close it with a written **Resolution**
comment (what was decided/done, not just a bare close or a PR's auto-close reference) —
the same convention wayfinder tickets already use. One closure vocabulary across both
forms means a session scanning closed issues never has to guess which kind of "done"
it's looking at.

**Who closes.** Only the orchestrator closes an issue that a slot worker or child works
on: a worker posts the Resolution and must leave it open (`Refs #N`, never a closing keyword
in a commit, PR title or PR body), and the `issue-close-guard` hook blocks the rest. This
skill's own closeout covers an owner-driven session outside the slot loop closing its own
`/todo` item: that session closes it itself, with `ARGUS_OWNER_CLOSE=1` on the command.

---

## Rules

- **Tickets state the goal, how it is measured and what must not change.** The worker chooses the steps. Known causes go in as hints.
- **GitHub issue is always the canonical record.** If `gh` is unreachable, return the prepared title and body to the user rather than writing a local TODO file.
- **One skill invocation = one TODO item.** If the user lists multiple, create all issues in one pass.
- **Proactive use:** when any work is explicitly deferred mid-task, create the issue immediately without waiting for the user to invoke `/todo`.
- **Never create docs/TODO.md in project dirs.**
- **Size gate, not this skill.** If the deferred work is unclear in scope, or clearly more than ~1 session, it's not a `/todo` issue — it's a wayfinder map (grilling if the scope is unclear, task-type if it's just large). Only invoke this skill for work that's both clear and small.
- **You choose the wave at filing** (`wave:w1`, `wave:w2` or `wave:later`, with a one-line reason as its first comment); the default is `wave:later` in every repo — see Step 3.
- **Every issue carries exactly one `type:`** — the commit-type label (`type:bug`, `type:feat`, `type:docs`, `type:chore`, …) in `$TYPE_LABEL`, set at filing (Step 3); a missing one is a sweep warning.
- **Every issue carries exactly one mode** — the `mode:*` label, set at filing (Steps 1 and 3). Unlike the wave, the mode is decided here: the filer knows best what the work needs. The owner may correct it later, swapping the label.
