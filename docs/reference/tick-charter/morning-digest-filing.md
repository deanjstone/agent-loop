---
summary: How the tick files its morning digest as structured sections in the day's example_app_6 briefing, the file shape, the exit codes and the retry.
read_when: You send the morning digest (step 18a, `morning_digest_due` true), or a `digest-*.json` in the loop-wake directory has no `.filed` beside it.
---

# Filing the morning digest in the day's briefing

Owner decision, 25 Nov 2026 07:45 AEDT ([example_conf/1690](https://github.com/acme-org/example_conf/issues/1690)): the digest is also filed to the hub's briefings, folded into that day's and later briefings. The chat still gets the `[tick-report] digest`; the same content also goes into that date's briefing on the hub, as one combined briefing per day.

1. Write `~/.argus/loop-wake/digest-<YYYY-MM-DD>.json` (the Sydney date), from the same state the message was built from:
   ```json
   {"built_at": "<ISO UTC>",
    "needs_you": [], "promotion_cards": [], "held_flags": [],
    "slots": [], "overnight_review": [], "errors": []}
   ```
   Every item is `{"title": the one line, "url": its main link, "action": the recommended action, "note": a time or a reason, "links": [{"label", "url"}]}`. Only `title` is required; links are `http(s)`. An empty section stays `[]`, so the page can say "none". Put every item the chat message carries in its section, with its recommended action, and nothing the message leaves out. `needs_you` are the items opened since 22:00 for the owner, `promotion_cards` the open flags, `held_flags` the flags held on owner steps, `slots` the slot line, `overnight_review` the review line, `errors` the open errors and blocked priorities.
2. Run `bash ~/repos/agent-loop/hooks/briefing-digest.sh put ~/.argus/loop-wake/digest-<YYYY-MM-DD>.json`.
3. Read the exit code:
   - 0: filed; `<file>.filed` is written.
   - 2: the file is invalid and the output names the item (`needs_you[2]: title is required`). Fix the file and run it again.
   - 3: the hub could not be read or written. Put one line in step 9's errors. The next tick runs the same command for any `digest-*.json` there with no `.filed` beside it.
4. Run `tick-read.sh --digest-sent` whatever the exit code: a failed filing never delays the chat message or the digest-sent mark.

Whichever of the digest and the overnight publish (`daily-briefing-publish.sh`) comes first, the day ends with one briefing holding both: [docs/runbooks/briefing-generator.md](../../runbooks/briefing-generator.md#the-morning-digest-example_conf1690). The page layout belongs to [example_app_6/527](https://github.com/acme-org/example_app_6/issues/527).
