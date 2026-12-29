---
summary: How the tick picks a new slot worker's model: the worker_model_default directive over the default, which is Haiku (directives v134, no end date).
read_when: Filling a slot whose model you must choose, or a launch-slot.sh call names no --model while a worker_model_default directive is live.
---

# Worker model, by directive

Moved out of the tick charter (`envs/wsl2/charters/orchestrator.md`) by example_conf#1835, so the charter stays inside its byte budget. The charter's Worker model rule still holds; this page adds the directive.

- **Lowest reasoning level.** Every launch sets the provider's lowest reasoning level: `effort: low` on `claudeAgent` and `antigravity`, and `variant: low` on the OpenCode-backed instances (`opencode`, `claude-api`, `opencode-token-pass`) when the model supports `low` (owner standing order, 20 Dec 2026 16:30 AEDT; config#2571). A model whose supported variants do not include `low` is launched with no variant, so an unsupported option never fails the launch (config#2596, `scripts/opencode-model-variants.json`).
- **The default.** A live `worker_model_default` directive (`{model, until}`, `model` `sonnet`, `haiku`, `opencode`, `claude-api` or `antigravity`, `until` exclusive) or a live provider order in `standing_orders` / `ordering` naming `antigravity` decides the launch in code when `scripts/launch-slot.sh` gets no `--model` (config#2784). With a live directive naming `antigravity` and the Gemini pool available (probe `ok`, not out, under its headroom line, not barred for the launch or issue), a launch without `--model` picks the first `ok` Gemini model in the fixed owner order `gemini-4-neon`, `gemini-4-hydrogen`, `gemini-4-carbon` (not price: Antigravity quota burn is unpublished; [config/2791](https://github.com/acme-org/config/issues/2791)) (`effort: low`, `provider: "antigravity"`, Gemini pool only; never at or below `~/aquila`) and explicit `--model opencode`, `haiku` or `claude-api` is refused; when Antigravity is unavailable or barred, the note says why and the normal order applies. With no live key the default is Haiku, with no end date (owner's directives v134, slots run Haiku only; the old trial cutoff was removed in [example_conf/1854](https://github.com/acme-org/example_conf/issues/1854)). `--model` wins outside a live Antigravity order, and an owner-ordered exception passes it explicitly. `launch-slot.sh worker-model` prints the model it would use and exits 1 on a malformed key, so nothing launches.
- **Until loop-state accepts the key.** loop-state (argus) must list `worker_model_default` in `directive-keys.json` before `directives_set` stores it. While that is not so, `launch-slot.sh` takes Haiku for every new slot with no `--model`, efficiency and budget-exempt issues included, so the tick passes no model by hand; record the model in each slot note.
- **Opus** is never a directive default. A `model:opus` issue keeps the charter's own rule.

## Token Pass gateway: a subscription provider (config#2568)

- **Where it sits.** The Vercel AI Gateway on Token Pass (`--model vercel[:<id>]`) is a subscription provider. The tick's model choice counts it after the free OpenCode models (owner order, 17 Dec 2026 10:27 AEDT). It is never a default and never a fallback: a slot takes it only when a caller names it.
- **Launch default.** A named `--model vercel` with no id takes `vercel/deepseek/deepseek-v4.1-flash` at reasoning variant `low` (owner, 20 Dec 2026 17:15 AEDT). Any Token Pass id from `scripts/token-pass-models.txt` may be named.
- **Allowance reading.** The gateway's allowance (a capped allowance with a paid-until date) is recorded in the provider readings, like the other providers (step details, Token Pass gateway readings).
- **Limits.** A 429 or an exhausted allowance on a gateway turn holds that gateway model. The slot it belongs to shows as failed or waiting, never running.
