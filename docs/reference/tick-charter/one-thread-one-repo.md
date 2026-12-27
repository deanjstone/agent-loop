---
summary: How the tick splits a multi-repo issue into a map plus one child per repo before it starts a slot, the sweep exemption, cross-owner children and the expand, switch, contract order.
read_when: The issue you are about to take changes more than one repo and carries no `sweep` label, or a worker reports it needs a second repo.
---

# Scope check: one thread = one repo

Moved out of the tick charter's size budget ([example_conf/1684](https://github.com/acme-org/example_conf/issues/1684)); the charter points here. Rationale and enforcement: `docs/instructions/one-thread-one-repo.md` ([example_conf/1765](https://github.com/acme-org/example_conf/issues/1765)).

1. **Count the repos.** Read the issue body and list each repo it changes. One repo, or a `sweep` label (a mechanical or byte-identical change pushed to many repos, one branch and PR per repo, each merged on its own green checks): take it as it stands, and a sweep worker's brief names `ARGUS_SWEEP=<owner/repo>#<N>`.
2. **Split a multi-repo issue without `sweep`.** Turn it into a `wayfinder:map` in the repo that owns the outcome and file one child per repo it changes, in that repo. Then take the first child instead. Never split in bulk: only an issue you are about to take.
3. **Order the children expand, switch consumers, contract.** Expand is additive and safe alone, then each consumer repo switches, and the breaking removal comes last. Each child is blocked by the one before (`gh api -X POST repos/<o>/<r>/issues/<child>/dependencies/blocked_by -F issue_id=<blocker .id>`). A 422 "already been taken" means the link exists.
4. **Label each child**: `wayfinder:task`, its own `type:`, `mode:afk`, the map's wave, and a body that names the one repo it changes.
5. **Close the map** when every child is closed (Map auto-close).
6. **Cross-owner children.** A GitHub sub-issue must share its parent's owner, so a child under the other owner (`deanjstone` versus `acme-org`) is not a sub-issue: the map lists it as a link with its position in the order, and you close the map when every listed child is closed. Whether blocked-by links cross owners is unconfirmed `[speculation]`; write the order in the map body as well.
7. **A worker that reports a second repo** (`needs_owner`, with what the other repo needs): split the issue as above, then resume the worker on its own repo's child.
