#!/usr/bin/env python3
"""Pick the next allowed provider for a slot whose worker is capped out (config#2617).

    echo '{"slot": {...}, "rung": "gate_only", "headroom": 14, "resume_line": 10,
           "probe": {"results": [...]}}' | python3 -I scripts/switch_provider.py

`slot` is the slot's row (issue, thread_id, provider, model, budget_exempt). `rung` is the budget
rung, `headroom` the week's headroom in points (null when unknown), `resume_line` the headroom above
which Claude starts stay stopped at a blocking rung (default 10). `probe.results` is the provider
probe's per-model rows (scripts/provider-probe.sh): {provider, model, result}.

Order: a non-Claude provider with a model that answered the probe, in probe order, first; then
Claude's Haiku. Claude is refused at a blocking rung (no_new_slots, gate_only) unless the slot is
budget-exempt or the headroom is known and at or below the resume line.

Prints one JSON object:
  {"action": "switch", "provider", "model", "steps": [...]}   the calls the tick makes, in order
  {"action": "refuse", "reason": "..."}                       nothing is allowed; change nothing

This script calls nothing: the tick runs the steps. Exit 0 on a switch, 3 on a refusal, 2 on a
malformed request.
"""

import json
import sys

BLOCKING_RUNGS = ("no_new_slots", "gate_only")
DEFAULT_RESUME_LINE = 10
CLAUDE_HAIKU_MODEL = "claude-haiku-5-5"
INSTANCE_BY_PROVIDER = {
    "opencode": "opencode",
    "vercel": "opencode-token-pass",
    "claude-api": "claude-api",
    "claude": "claudeAgent",
}


def model_for_provider(provider, model):
    if provider == "opencode" and not model.startswith("opencode/"):
        return "opencode/" + model
    if provider == "vercel" and not model.startswith("vercel/"):
        return "vercel/" + model
    return model


def steps_for(slot, provider, model):
    instance = INSTANCE_BY_PROVIDER[provider]
    return [
        {
            "tool": "t3_thread_configure",
            "args": {
                "threadId": slot["thread_id"],
                "modelSelection": {"instanceId": instance, "model": model},
            },
        },
        {
            "tool": "slot_start",
            "args": {"issue": slot["issue"], "thread_id": slot["thread_id"], "provider": provider, "model": model},
        },
        {"tool": "t3_thread_send", "args": {"threadId": slot["thread_id"], "message": "continue", "mode": "queue"}},
    ]


def claude_block_reason(slot, rung, headroom, resume_line):
    """Why Claude may not start this slot, or None when it may."""
    if rung not in BLOCKING_RUNGS or slot.get("budget_exempt") is True:
        return None
    if not isinstance(headroom, (int, float)) or isinstance(headroom, bool):
        return "budget rung {} and headroom unknown: Claude starts stay stopped".format(rung)
    if headroom > resume_line:
        return "budget rung {} at headroom {} (above the {} resume line): Claude starts stay stopped".format(
            rung, headroom, resume_line
        )
    return None


def choose(request):
    slot = request["slot"]
    if not isinstance(slot, dict) or not isinstance(slot.get("thread_id"), str) or not isinstance(slot.get("issue"), str):
        raise ValueError("slot needs issue and thread_id")
    rung = request.get("rung")
    headroom = request.get("headroom")
    resume_line = request.get("resume_line", DEFAULT_RESUME_LINE)
    rows = (request.get("probe") or {}).get("results") or []
    if not isinstance(rows, list):
        raise ValueError("probe.results is not a list")

    current = slot.get("provider")
    capped_model = slot.get("model") if isinstance(slot.get("model"), str) else None
    for row in rows:
        provider = row.get("provider")
        if row.get("result") != "ok" or provider not in INSTANCE_BY_PROVIDER or provider == "claude":
            continue
        model = model_for_provider(provider, str(row.get("model", "")))
        if model == capped_model:
            continue
        return {"action": "switch", "provider": provider, "model": model, "steps": steps_for(slot, provider, model)}

    if current != "claude":
        reason = claude_block_reason(slot, rung, headroom, resume_line)
        if reason is None:
            return {
                "action": "switch",
                "provider": "claude",
                "model": CLAUDE_HAIKU_MODEL,
                "steps": steps_for(slot, "claude", CLAUDE_HAIKU_MODEL),
            }
        return {"action": "refuse", "reason": reason}
    return {"action": "refuse", "reason": "no allowed provider answers the probe"}


def capped_slots(slots, probe_results, rung, headroom, resume_line=DEFAULT_RESUME_LINE):
    """Each running slot whose model the probe reports capped, with the next allowed provider or the reason.

    `slots` are loop-state slot rows, `probe_results` the probe's per-model rows. Used by tick-read so the
    tick sees, for each capped-out worker, where it can go and why it cannot (config#2617)."""
    capped = {}
    for row in probe_results if isinstance(probe_results, list) else []:
        if isinstance(row, dict) and row.get("result") == "capped":
            capped[(row.get("provider"), model_for_provider(str(row.get("provider")), str(row.get("model", ""))))] = True
    listed = []
    for slot in slots if isinstance(slots, list) else []:
        if not isinstance(slot, dict) or slot.get("state") != "running":
            continue
        provider = slot.get("provider")
        model = slot.get("model")
        if not isinstance(provider, str) or not isinstance(model, str):
            continue
        if (provider, model_for_provider(provider, model)) not in capped:
            continue
        plan = choose(
            {
                "slot": slot,
                "rung": rung,
                "headroom": headroom,
                "resume_line": resume_line,
                "probe": {"results": probe_results},
            }
        )
        entry = {"issue": slot.get("issue"), "thread_id": slot.get("thread_id"), "provider": provider, "model": model}
        if plan["action"] == "switch":
            entry["next"] = {"provider": plan["provider"], "model": plan["model"]}
            entry["blocking_reason"] = None
        else:
            entry["next"] = None
            entry["blocking_reason"] = plan["reason"]
        listed.append(entry)
    return listed


def main(argv):
    try:
        request = json.load(sys.stdin)
        if not isinstance(request, dict):
            raise ValueError("request is not an object")
        result = choose(request)
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        print("switch-provider: bad request: {}".format(error), file=sys.stderr)
        return 2
    if "--dry-run" in argv:
        result["dry_run"] = True
    json.dump(result, sys.stdout, separators=(",", ":"))
    print()
    return 0 if result["action"] == "switch" else 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
