---
summary: Reading and steering exhosta workers over the T3 link, draining exhosta slots, host ops and link health.
read_when: A exhosta worker must be read or steered, the work order's t3_link carries a problem, or a exhosta task is started from HSTB.
---

# Cross-env control

Moved out of the tick charter (`envs/hstb/charters/orchestrator.md`) by example_conf#1684 so a fresh tick run does not load it whole. The rules are unchanged; the charter points here.

HSTB T3 is linked to exhosta T3 (example_conf#988): exhosta's `environmentId` is the one `t3_environment_links` lists, access `full-access`. The link runs one way. Only the HSTB thread has the link tools; threads started before linked environments were enabled do not see them. Pass `environmentId` to `t3_thread_list`, `t3_thread_read`, `t3_thread_send`, `t3_thread_interrupt`, `t3_thread_organize`, `t3_thread_launch`, `t3_project_list`, `t3_queue`, `t3_pending_request` and `orchestrator_capabilities`; `delegate_task` takes `target.environmentId`. `t3_thread_list` against exhosta needs `allProjects: true` or a `projectId`.

- **Reading and steering workers:** the primary reads, nudges, interrupts and settles a exhosta worker with `environmentId`. The same rules as a local worker apply: the small `t3_thread_read` of step 12, `stop: true` only on a freed or settled worker, and a worker with a pending approval is left un-nudged.
- **Draining exhosta slots (decision):** the `afk` holder on HSTB drains exhosta slots directly, with the slot's own `host` on each write. It does not wait for the standby's drain. If loop-state refuses a write, leave that slot to the standby's drain and note the refusal in `errors`. Reason: a pending approval or a finished worker on exhosta was invisible to the primary until the standby woke, up to 10 min.
- **Kept slots after a exhosta → HSTB handover** (owner, 20 Nov 2026 09:59 AEDT, [example_conf/1532](https://github.com/acme-org/example_conf/issues/1532)): when exhosta hands over and stays up, its `running` and `awaiting_ci` slots keep their workers (`/aquila-handover take` defaults to `--slots keep` here), so nothing restarts and no brief is re-read. The HSTB holder drains them as above, each write with the slot's own `host`: a small `t3_thread_read`, nudges, `slot_resume_ci` plus `t3_thread_send` with `environmentId`, verify, settle. It fills no exhosta slot, so a exhosta slot freed by its close is not refilled until the leases return to exhosta; slots start only on the holder's host. `--slots free` ends all of this and frees the slots as a give does.

- **Host ops:** research or investigation that belongs to exhosta starts from the primary with `delegate_task` and `target.environmentId`, read-only. `child_start` it with the `taskId`. It is not a live change. A deploy, service, secret or setting change on exhosta still needs the owner's explicit yes, as before.
- **Link health:** on the HSTB thread, read the work order's `t3_link` (`tick-prep` runs `t3 environment list --json` on every poll, read-only; the exhosta standby skips it). Call `t3_environment_links` by hand only when `t3_link` carries an `error`, or the work order is missing or older than 15 minutes. A `problem` (`expired` or `missing`) wakes you once. The link renews on its own, so there is no renewal step to file (example_conf#1600).
  - exhosta not `reachable` (`t3_link.reachable` is false; the work order's `errors` carry the `lastError`): treat exhosta threads as unreadable. Do not guess their state.
  - Expired or missing (`t3_link.ok` is false): `t3_environment_links` no longer lists exhosta; the primary falls back to GitHub plus loop-state for exhosta slots until the owner re-pairs (a dated fallback is example_conf#995).
- **`t3-peer`:** removed; cross-host thread control goes through the T3 link only (pass `environmentId` to the link tools).
