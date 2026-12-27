#!/usr/bin/env python3
"""The computed per-provider launch verdict for the tick's first call (config#2614).

scripts/tick-read.sh gathers the state and calls build() to print `launch_blockers`:
per provider allowed or blocked with its code-derived reason (budget rung, headroom
lines, priority pause, slot caps, host gate holds), `can_start_any`, the
`blocking_reasons` every provider shares, notes (a priority pause notes the
non-priority queue and, per config#2625, whether takeable priority rows can start), and
the `errors` text built from the structure.

The tick never types that errors text: `scripts/tick-launch-errors.sh` reads the
saved structure and prints the JSON array for status_tick `errors`.

  python3 scripts/launch_blockers.py errors [<launch-blockers.json>]   print the errors JSON array
"""
import json
import sys

PROVIDERS = ("claude", "codex", "antigravity", "opencode", "kiro", "claude-api", "vercel")
BLOCKING_RUNGS = ("no_new_slots", "gate_only")
PROBE_MAX_AGE_SECONDS = 30 * 60


def _entry(name, reasons):
    if reasons:
        reason = "; ".join(item["detail"] for item in reasons)
        return {
            "status": "blocked",
            "summary": "blocked ({})".format(reason),
            "reason": reason,
            "reason_code": reasons[0]["code"],
            "reasons": reasons,
        }
    return {"status": "allowed", "summary": "allowed", "reason": None, "reason_code": None, "reasons": []}


def _add(reasons, code, detail):
    if not any(item["code"] == code and item["detail"] == detail for item in reasons):
        reasons.append({"code": code, "detail": detail})


def _probe_reason(probe_entry):
    """A probe reading that shows no ok model blocks; a missing or older-than-30-minutes reading does not (config#2627)."""
    if not isinstance(probe_entry, dict):
        return None
    age = probe_entry.get("age_seconds")
    if not isinstance(age, (int, float)) or isinstance(age, bool) or age > PROBE_MAX_AGE_SECONDS:
        return None
    if probe_entry.get("state") == "ok":
        return None
    checked = probe_entry.get("checked_at") if isinstance(probe_entry.get("checked_at"), str) else "time unknown"
    return "provider probe {} (checked {})".format(probe_entry.get("state") or "down", checked)


def provider_reasons(name, claude_rung, provider_entry, priority_paused, slot_used, slot_cap, gate_holds, probe_entry=None):
    """Every blocking reason that applies to one provider, in a stable order."""
    reasons = []
    if priority_paused:
        _add(reasons, "priority_pause", "priority pause")
    if slot_cap is not None and slot_used >= slot_cap:
        _add(reasons, "slot_cap", "slot cap reached ({}/{})".format(slot_used, slot_cap))
    for line in gate_holds or []:
        _add(reasons, "hold", "hold ({})".format(line))
    probe_detail = _probe_reason(probe_entry)
    if probe_detail:
        _add(reasons, "probe_down", probe_detail)
    if name == "claude" and claude_rung in BLOCKING_RUNGS:
        _add(reasons, "budget_rung", "budget rung {}".format(claude_rung))
    entry = provider_entry if isinstance(provider_entry, dict) else None
    if entry is not None:
        line = entry.get("line") if isinstance(entry.get("line"), str) else None
        if line is None and isinstance(entry.get("rung"), str):
            line = entry.get("rung")
        out_reason = entry.get("out_reason") if isinstance(entry.get("out_reason"), str) else None
        in_routing = entry.get("in_routing")
        if in_routing is None and isinstance(entry.get("routable"), bool):
            in_routing = entry.get("routable")
        # Claude's own budget rung already gives the same gate_only/no_new_slots stop.
        if not (name == "claude" and any(item["code"] == "budget_rung" for item in reasons)):
            if line in BLOCKING_RUNGS:
                _add(reasons, "headroom", "headroom line {}".format(line))
            elif in_routing is False or entry.get("routable") is False:
                if out_reason == "headroom":
                    _add(reasons, "headroom", "headroom line {}".format(line or "blocked"))
                elif out_reason == "full_stop":
                    _add(reasons, "budget_rung", "budget rung gate_only")
                elif out_reason == "retry_after":
                    until = entry.get("out_until")
                    _add(reasons, "provider_out", "provider out (retry_after{})".format(" until {}".format(until) if until else ""))
                elif out_reason == "low_remaining":
                    _add(reasons, "provider_out", "provider out (low remaining)")
                elif out_reason == "pace":
                    _add(reasons, "provider_out", "provider out (pace)")
                elif out_reason:
                    _add(reasons, "provider_out", "provider out ({})".format(out_reason))
                else:
                    _add(reasons, "provider_out", "provider out")
    return reasons


def build(claude_rung=None, providers=None, priority_paused=False, priority_waiting=0,
          slot_used=0, slot_cap=None, gate_holds=None, notes=None, probe=None):
    """The launch_blockers structure from the tick-read state.

    A priority pause stops only non-priority work (config#2625): it blocks providers
    only when no priority work is takeable (`priority_waiting` is 0 or unset)."""
    providers = providers if isinstance(providers, dict) else {}
    probe = probe if isinstance(probe, dict) else {}
    waiting = priority_waiting if isinstance(priority_waiting, int) and not isinstance(priority_waiting, bool) else 0
    pause_blocks = priority_paused is True and waiting <= 0
    built = {}
    for name in PROVIDERS:
        built[name] = _entry(name, provider_reasons(
            name, claude_rung, providers.get(name), pause_blocks,
            slot_used if isinstance(slot_used, int) else 0,
            slot_cap if isinstance(slot_cap, int) else None,
            gate_holds or [],
            probe.get(name),
        ))
    reason_sets = [{item["code"] for item in entry["reasons"]} for entry in built.values()]
    shared = set.intersection(*reason_sets) if reason_sets else set()
    blocking = []
    for name in PROVIDERS:
        for item in built[name]["reasons"]:
            if item["code"] in shared and item["code"] not in blocking:
                blocking.append(item["code"])
    structure = {
        "can_start_any": any(entry["status"] == "allowed" for entry in built.values()),
        "blocking_reasons": blocking,
        "notes": [str(note) for note in (notes or [])],
        "providers": built,
    }
    structure["errors"] = errors_text(structure)
    return structure


def errors_text(structure):
    """The status_tick `errors` lines built from launch_blockers, never typed by the tick."""
    if not isinstance(structure, dict):
        return []
    providers = structure.get("providers") if isinstance(structure.get("providers"), dict) else {}
    blocking = structure.get("blocking_reasons") if isinstance(structure.get("blocking_reasons"), list) else []
    notes = structure.get("notes") if isinstance(structure.get("notes"), list) else []
    lines = []
    blocked = [(name, entry) for name, entry in providers.items() if isinstance(entry, dict) and entry.get("status") == "blocked"]
    all_blocked = bool(providers) and len(blocked) == len(providers)
    if all_blocked and blocking and all(
        {item.get("code") for item in (entry.get("reasons") or [])} == set(blocking)
        for _, entry in blocked
    ):
        first = blocked[0][1].get("reasons") or []
        details = []
        for code in blocking:
            detail = next((item.get("detail") for item in first if item.get("code") == code), None)
            if detail and detail not in details:
                details.append(detail)
        lines.append("launch: all providers blocked ({})".format("; ".join(details)))
    else:
        for name, entry in blocked:
            lines.append("launch: {} blocked ({})".format(name, entry.get("reason")))
    for note in notes:
        lines.append("launch: {}".format(note))
    return lines


def main(argv):
    if not argv or argv[0] != "errors" or len(argv) > 2:
        print("usage: launch_blockers.py errors [<launch-blockers.json>]", file=sys.stderr)
        return 64
    try:
        if len(argv) == 2 and argv[1] != "-":
            with open(argv[1], encoding="utf-8") as handle:
                data = json.load(handle)
        else:
            data = json.load(sys.stdin)
    except (OSError, ValueError) as error:
        print("launch_blockers: cannot read the saved structure ({})".format(error), file=sys.stderr)
        return 1
    if isinstance(data, dict) and isinstance(data.get("launch_blockers"), dict):
        data = data["launch_blockers"]
    print(json.dumps(errors_text(data), separators=(",", ":"), ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
