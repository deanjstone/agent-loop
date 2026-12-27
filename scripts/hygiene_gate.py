"""Whether the backlog hygiene child may start this tick (config#2618).

tick-read.sh calls hygiene_line() with the gates it already reads and prints the line as its `hygiene`
key. The tick starts the child on `hygiene: start` and does not re-judge it.

Precedence, first match wins (only one reason is ever printed):
  1. due_unread     the work order's hygiene_due is missing or not a boolean
  2. not_due        hygiene_due is false
  3. open_batch     a hygiene batch issue is already open (work order hygiene_pass)
  4. host_gate      a load, io, memory, disk or quiet-window gate holds new starts on this host
  5. priority_pause the off-priority queue is paused; hygiene is blocked unless priority_exempt is true
     (the directives key hygiene_priority_exempt, owner answer 26 Dec 2026, config#2766)
  6. budget_rung    the budget rung starts no new slots (no_new_slots, gate_only); no_opus does not
                    block the Sonnet hygiene child
  7. slot_cap       every slot is used (slot_cap None means no cap)
"""

BLOCKING_RUNGS = ("no_new_slots", "gate_only")


def hygiene_line(due, open_issue, host_gate, priority_paused, budget_rung, slot_used, slot_cap, priority_exempt=False):
    """The single `hygiene:` line for this tick."""
    if due is None:
        return "hygiene: blocked: due_unread"
    if due is False:
        return "hygiene: not due"
    if open_issue:
        return "hygiene: blocked: open_batch"
    if host_gate:
        return "hygiene: blocked: host_gate"
    if priority_paused and not priority_exempt:
        return "hygiene: blocked: priority_pause"
    if budget_rung in BLOCKING_RUNGS:
        return "hygiene: blocked: budget_rung"
    if slot_cap is not None and slot_used >= slot_cap:
        return "hygiene: blocked: slot_cap"
    return "hygiene: start"
