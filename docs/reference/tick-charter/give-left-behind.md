---
summary: The give left behind check: run handover-state.sh check before any other step when give.json exists, and how an abandoned give is handled.
read_when: Right after the tick's first call, when ~/.argus/loop-wake/give.json exists.
---

# A give left behind

Moved out of the tick charter (example_conf#1638) to keep it inside its byte budget.

Right after the first call, when `~/.argus/loop-wake/give.json` exists, run `bash ~/repos/agent-loop/scripts/handover-state.sh check` before any other step. An `abandoned` give (it started in an earlier boot, or its `--until` has passed) is not resumed: follow Owner-directed handover, A give cut off by a shutdown, and say so in the turn text.
