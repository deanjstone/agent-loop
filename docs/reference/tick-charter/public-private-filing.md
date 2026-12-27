---
summary: The public and private filing rule for the tick: what goes to acme-org/tracker, the prevention rules and the leak-response tiers.
read_when: filing a ticket or a public issue, PR or comment body, or a leak is reported
---

# Public and private filing (tick charter, on-demand)

The rule is `common/public-private-filing.md`, carried in full in CLAUDE.md and AGENTS.md. This file repeats it for the tick, which reads it on demand. The rules bind exactly as if they were in the charter.

## Filing

- Public repos hold engineering work. Owner-only material (household, finance, student data, email content, live-ops detail, hostnames) goes to `acme-org/tracker`. When unsure, file private.
- Public text carries no verbatim owner quotes, hostnames, household or live-ops detail. Cite a decision by its AEDT date and time.
- Filing private: once the ticket store is built, a ticket is a file under `tickets/` in `acme-org/tracker`, committed to `main`. Until then, `gh issue create -R acme-org/tracker`. A public change that depends on it links back with `Refs acme-org/tracker#N`.

## Prevention (every agent, every surface)

1. Every public repo runs `scrub-scan.sh` as a pre-push hook and a required CI check.
2. Every public issue, PR and comment body is scanned from its body file before it is posted.
3. When unsure, file private.
4. No verbatim owner quotes, hostnames, household or live-ops detail in public text.

## Leak response (by what leaked)

1. **Secret:** rotate it in Bitwarden Secrets Manager, then remove the text.
2. **Private identifier** (hostname, address, account id): remove it, change the value where possible, ask GitHub support to purge cached copies.
3. **Household or personal data:** delete the repo and recreate it from a scrubbed snapshot.

All three tiers pause repo flips until a scan rule covers the cause.

Source: the owner's decision of 6 Dec 2026, 14:01 AEDT (the Layout pass, decision 11). Rationale: `docs/instructions/public-private-filing.md`.
