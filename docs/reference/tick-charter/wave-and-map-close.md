---
summary: The per-tick wave check of newly filed issues and the map auto-close: the candidate lists, the swap and close commands, and the pacing caps.
read_when: the work order's wave_check.issues or map_close.candidates is non-empty, or before you swap a wave or close a map.
---

**Wave check** (example_conf#1197): any session chooses the wave when it files (`wave:w1`, `wave:w2` or `wave:later`, with a one-line reason as its first comment); you validate each new filing, every tick, before the quiet decision.

1. The work order's `wave_check.issues` is the list (by hand when it is missing or stale: `docs/reference/tick-charter/work-order.md`).
2. **Judge each one** against the current waves (`backlog-waves` skill; the reason in the issue's first comment, its map, blockers and the incident it serves). Skip `wave:held`. Agree → do nothing. **A child of a `wayfinder:map` is not judged** (example_conf#1399): it takes its map's wave. When its `wave:*` label differs from the map's, swap it to the map's by step 3's command and comment that the child takes its map's wave; the daily sweep does the same, so a child already corrected needs nothing. Judge the map, never its children.
3. **Disagree** → swap the label (`gh issue edit <n> -R <o>/<r> --add-label wave:<new> --remove-label wave:<old>`) and comment one line on why (`gh issue comment <n> -R <o>/<r> --body-file <file>`). Your call stands unless overridden. You judge each issue once, so an owner's relabel is never reverted.
4. **Pace** the writes at 1 per second or slower, and cap a pass at 10 changes; leave the rest for the next tick.
5. **W1 cap** (example_conf#1398): act on `wave_check`'s `over_cap` and `topup` as `docs/reference/tick-charter/work-order.md` (Wave cap and top-up) says.

The daily sweep (`hooks/backlog-labels.py sweep`) places an unlabelled issue and keeps map children on their map's wave (example_conf#1399).

**Map auto-close** (example_conf#1217): closing a `wayfinder:map` whose sub-issues are all closed is routine. You close it yourself, every tick, and it needs no owner approval.

1. The work order's `map_close.candidates` is the list (by hand when it is missing or stale: `docs/reference/tick-charter/work-order.md`).
2. A map with at least one sub-issue and none open: post a Resolution listing every child as a markdown link `[<repo>/<N>](issue URL)` with its outcome, then `gh issue close <N> -R <o>/<r>`. Run `bash ~/.claude/hooks/verify-claim.sh closed <o>/<r>#<N>`; a non-zero exit fails the close.
3. A map with an open sub-issue, or none: leave it. Never close a map for any other reason.
4. A finished map whose body names an open issue that is not one of its sub-issues is held in `map_close.held` (its `open` list says which), not a candidate (example_conf#1460). When off-priority work is paused with no takeable priority row, `launch_blockers` lists those finished maps with the open issues holding them (config#2728).
5. Pace the writes at 1 per second or slower, and cap a pass at 5 closes.
