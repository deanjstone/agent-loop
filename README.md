# agent-loop

Call sign: **aquila**. Runs a backlog of GitHub issues through coding-agent worker threads: an orchestrator picks
issues, workers build them on branches, and a shared state service keeps slots, leases and the owner's decisions.

| Path | What it is |
|---|---|
| [`apps/loop-state-mcp`](apps/loop-state-mcp/README.md) | MCP server for slots, leases, ledger and directives (SQLite) |
| [`apps/agent-engine`](apps/agent-engine/README.md) | Local HTTP service behind the CLI: context, search and links |
| [`apps/agent-cli`](apps/agent-cli/README.md) | Command line client for the engine |
| [`apps/ticket-store`](apps/ticket-store/README.md) | Tickets as files, ranked for the loop |
| `packages/bearer-auth` | Bearer token check shared by the services |
| `agents/` | Agent profiles, the render pipeline and the generated briefs |
| `hooks/`, `scripts/`, `envs/` | Orchestrator and worker hooks, charters, skills and systemd units |

## Develop

Needs Node 22.13 or later, pnpm, and for the hook tests `bats`, `jq` and `python3`.

```sh
pnpm install --frozen-lockfile
pnpm build && pnpm typecheck && pnpm test
bash scripts/check.sh
```

The hook tests also need `gitleaks` on `PATH`: `scripts/handover-give.sh` and the worker scripts refuse to push or post without it. CI installs the pinned version in both the `Hooks and scripts` and `Scrub scan` jobs through `.github/actions/install-gitleaks`.

## Before you run it

Running the loop needs Linux or WSL2, T3 Code, Claude and a GitHub account. A second host, other model providers,
a notice board and a memory vault are optional: each stays off until you configure it.

This first release is the code and its tests, not a one-command install. Hook registration in your harness
settings, the systemd units under `envs/*/systemd` and the paths they name are set up by hand. The units and
scripts expect the clone at `~/repos/agent-loop`. `wsl2` and `homelab` are the host role names the scripts use.
`example_conf` and `acme-org` are placeholders for your own repository and account names.

`bash scripts/close-verify.sh` checks a closed issue's claims. `links.json` holds placeholder service addresses and the
trusted logins are in `hooks/trusted-issue-authors.json`; replace both with your own.

The command guards the workers rely on (merge gate, issue-close guard, claim checks) live in
[agent-guardrails](https://github.com/deanjstone/agent-guardrails); `guardrails.pin` names the commit used here.

## Configuration

See `.env.example` and the `.env.example` in each service. Nothing in this tree holds a real value.

Private values (real domains, addresses, account names, vault paths) come from one settings file outside the repo:
copy `settings.example.env` to `~/.config/agent-loop/settings.env` (or point `AGENT_LOOP_SETTINGS` at your copy) and
fill in each value. `bash scripts/private-value.sh <KEY>` reads it after the environment and before the per-key files
and Secrets Manager. A missing key exits 1 and names the key and the settings file path.
`--sync` and `--check` read the keys declared as `# BWS secret <KEY>:` lines in `.env.example`; if it declares none,
both exit 1 with a message instead of succeeding with 0 keys.

## Deploy

A push to the `deploy` branch deploys only the apps whose files changed. The jobs run on self-hosted deploy
runners that you register for your own repository, configured via the `AGENT_LOOP_WSL2_RUNNER` and
`AGENT_LOOP_HOMELAB_RUNNER` GitHub Actions repository variables (JSON label arrays, see `settings.example.env`).
Nothing deploys from `main` or from a pull request.

## Licence

Apache-2.0 (`LICENSE`). See `NOTICE`.
