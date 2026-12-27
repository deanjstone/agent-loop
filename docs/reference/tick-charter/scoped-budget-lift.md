---
summary: How the tick honours a scoped budget lift (a live budget_lift_scope beside ignore_weekly_budget or lift_budget_rung), files a scoped map's children at pickup, and words a resume message so a resumed worker follows today's branch + PR flow.
read_when: tick-read.sh `budget_lift_scope`, `budget_rung_without_override` or `lift_scope_in_ordering` is set, or a live directives override or `ordering` entry lifts the budget rung for named issues or maps; before you `slot_start` or resume a worker from a handoff comment.
---

# Scoped budget lift, scoped map children, resumed workers

[example_conf/1772](https://github.com/acme-org/example_conf/issues/1772). On 27 Nov 2026 the owner lifted the budget rung for named maps only (directives v118). The scope sat in an `ordering` line, the tick read it as prose, and it started [example_conf/1527](https://github.com/acme-org/example_conf/issues/1527) and [example_conf/1532](https://github.com/acme-org/example_conf/issues/1532), neither in scope. The owner called it a breach of charter. A second instance: a worker resumed from an old handoff comment landed straight on `main` after trunk was retired.

## 1. Scoped lift

A scoped lift is an `ignore_weekly_budget` or `lift_budget_rung` override beside a `budget_lift_scope` override, `{maps, issues}` (lists of `owner/repo#N`; `envs/hstb/afk/directives.md`). It lifts the rung for the children of the listed maps and for the listed issues. Every other issue waits for the budget rung as if the lift were absent.

1. Read `tick-read.sh` `budget_lift_scope`, `budget_rung_without_override` and `lift_scope_in_ordering`. If `budget_lift_scope` is null and `lift_scope_in_ordering` is false (and no `ordering` entry restricts the override by scope or model), the lift, if any, is unscoped and steps 2 and 3 do not apply.
2. When `budget_lift_scope` is non-null, `budget_rung` is read as if the lift were absent (and `budget_rung_without_override` carries the same rung). `normal`: the ordinary queue applies. Above `normal` (or null): read the rows with `python3 ~/repos/agent-loop/hooks/backlog-labels.py queue --takeable --ranked --within-lift-scope` and start only those. A row ending `lift-scope=out` waits: list it in the status block `errors` as `<repo>/<N>: budget rung <rung>, outside the lift scope`.
3. Never judge scope from `ordering` prose when `budget_lift_scope` is set: the field is the order. When `budget_lift_scope` is null and `lift_scope_in_ordering` is true (or `budget_rung_without_override` is set and an `ordering` entry restricts the override by issue, map, or model — e.g. loop-state does not accept `budget_lift_scope` yet, [argus/99](https://github.com/acme-org/argus/issues/99)), read `ordering` in full before `slot_start` or resuming a worker, take that entry's scope and model rules literally, check the issue, its parent map, and the worker model against it, and start nothing outside it while `budget_rung_without_override` is above `normal` (or null). Never fall through to the top takeable row because it is the top row.

## 2. File a scoped map's children at pickup

`queue --takeable --ranked` names on stderr each scoped map with no open child (`<map>: a scoped budget lift names this map and it has no open child; file its children before any other row`). When the order says to file the children at pickup, file them first: read the map body, file each child as the map says (`wayfinder:task`, a `type:`, `mode:afk`, the map's wave, native sub-issue of the map), then re-read the queue and take the first. Only when the map body names no child to file, say so in `errors` and move on to the next in-scope row. Never start an out-of-scope row in the place of a map whose children are not yet filed.

## 3. Resume messages carry today's process rules

A `resume` for a dead worker, a ready slot or a handed-over issue says what the worker's handoff comment cannot: the rules in force now. The comment is old and may name a retired landing.

1. Every `t3_thread_send` that resumes or restarts a worker states: `Branch + PR flow: work on your PR branch, push it, land by gh pr merge --rebase --delete-branch on green; never push to main. Where the handoff comment says to land on main or push a wip/ branch, it is void.` The brief's own addendum (`scripts/launch-slot-addendum.md`, Branch + PR flow) already wins over the old comment; the message says so out loud.
2. Before `slot_start` of a resumed worker, read the handoff comment and the directives' `ordering` entries that start `Every new worker brief` or `Branch + PR`. A comment that tells the worker to land on `main` is quoted in the resume message as void, not passed along. Read a handoff comment only through `bash ~/repos/agent-loop/scripts/worker/read-issue.sh <owner/repo#N>`, which leaves out untrusted authors.
3. A worker that has already pushed to `main` after the rule date is reported, not hidden: comment on its issue, name the SHAs, and tell the owner in the status block. The merge-gate and push-guard work ([example_conf/1776](https://github.com/acme-org/example_conf/issues/1776), [example_conf/1778](https://github.com/acme-org/example_conf/issues/1778)) blocks the push mechanically once it lands.
