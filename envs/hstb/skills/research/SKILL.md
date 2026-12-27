---
name: research
description: >
  Investigate a question against high-trust primary sources and write findings to a Markdown
  file, each claim cited. Use to research a topic, gather docs or API facts, delegate
  reading to a background agent, resolve a wayfinder `research` ticket, or inventory a repo
  ("read these files in full and report every X").
---

Spin up a background agent to do the research, so the main session keeps working while it reads.

Use the `Agent` tool (`subagent_type: general-purpose`, `run_in_background: true` unless the result is needed before continuing) and brief it with:

1. The exact question, not a vague topic.
2. Investigate against **primary sources** — official docs, source code, specs, first-party APIs — not a secondary write-up of them. Follow every claim back to the source that owns it.
3. Write the findings to a single Markdown file, citing each claim's source.
4. When the subject is an outside practice, tool or idea, evaluate it on merit. A conflict with a current rule or setup is an input, never a stopping point. For each finding give the benefit with evidence, what in our setup blocks it, the concrete change that would unblock it, and its cost. Read the primary sources fully, including the files and repos they link, before concluding.
5. Save it where the repo already keeps such notes; match the existing convention, and if there is none, put it somewhere sensible and say where.
6. Stop below the GitHub quota reserve (see below).

## Stay above the GitHub quota reserve

Every agent on a host shares one 5,000/h GitHub quota, and a read-only audit can drain it: on 26 Nov 2026 a trunk-health report subagent read 1,728 main runs, 460 deploy runs, 92 job lists, 23 attempt lists and 66 logs, and the quota hit 0, which stalled the tick, the workers and the owner chat ([example_conf/1725](https://github.com/acme-org/example_conf/issues/1725)). Put these in the brief of any audit, research or report agent that calls `gh` or the GitHub API:

- **Check before you fan out, and about every 200 calls:** `bash ~/repos/agent-loop/scripts/gh-quota.sh`. It prints the remaining core and GraphQL quota (reading it costs none) and exits 75 below the reserve (default 1,000; `--reserve N` or `GH_QUOTA_RESERVE`).
- **On exit 75, stop.** Write the findings so far, say what was not covered and when the quota resets (the helper's line names it), and report partial coverage. Never retry in a loop and never wait it out by polling.
- **Prefer local and cached sources before the REST API:** `git log` and `git show` on a local clone, `~/.argus/loop-wake/work-order.json`, `~/.argus/loop-wake/gh-quota.log`, and the hub's cached reads. Ask GitHub only for what they do not hold, and narrow every list by date, branch or label.

## Resolving a wayfinder `research` ticket

Brief the agent with the ticket's exact question. It should:

- Work on a throwaway `research/<name>` branch. If the calling session's own working directory isn't a git repo (so `isolation: "worktree"` can't create one — see `fact_agent_worktree_isolation_requires_git_cwd`), have the agent `cd` into the real repo itself and run `git worktree add /tmp/wf-research-<name> -b research/<name> origin/main`, then clean the worktree up when done.
- Post the findings as a comment on the ticket with a link to the file/branch.
- Never close the ticket or edit the map — resolving the ticket (closing it, recording the answer in Decisions-so-far) is the calling session's job, not the research agent's.

## Repo inventory

When the question is "what does this repo actually contain or do about X" — an inventory, not a web lookup — skip the file and get the answer back inline. Build the file list yourself first with a targeted `Glob`/`Grep` (cheap, and it keeps the subagent from re-deriving scope), then brief one subagent with this template. Use `subagent_type: Explore` (read-only); the template overrides its default of reading excerpts.

```text
Repo: <absolute path> — <one line on what the repo is>.
Question: <the exact inventory wanted, e.g. "every mechanism this repo uses to deploy its config">.

Read each of these files in full with the Read tool — not excerpts, not grep hits:
1. <path>
2. <path>
...
If a listed file points at another file that is part of the answer, read that too and name it.

Report the full relevant content, not a summary: quote commands, paths and values exactly.
Group the output by <environment | mechanism | file>. Note any listed file that is missing or empty.
Under <N> words total.

Do not: edit, commit or run anything that writes; touch live systems, settings or memory; read outside <repo path>.
```

Reuse the same brief for follow-up questions on the same repo by swapping only the question and file list.

## Shell commands that stop a child on an approval prompt

A research child has no one to answer a tool-approval prompt, so a command that asks stalls it until the owner does (example_conf#1701: a `curl -X GET $U/$f` loop over five URLs stopped one on 25 Nov 2026). Keep every command plain:

- For a GET use plain `curl URL`, with no `-X GET`, `-X HEAD` or `-X OPTIONS` (`-I` or `-i` for headers).
- Write each URL as a literal URL in its own call, not a loop variable (`$U/$f`): Claude Code cannot check a variable before it runs and asks, whatever the allow rules say.
- A POST, PUT, PATCH or DELETE is not research. Do not send one; put the question on the issue instead.
