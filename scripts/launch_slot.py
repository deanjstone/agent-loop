"""JSON and text assembly for scripts/launch-slot.sh (example_conf#1559). Standard library only.

  launch_slot.py issue <gh issue json> <issue text out> <owner/repo> <number>
      Writes the issue text the brief takes (`# <title>`, a blank line, the body), the slot
      section naming the exact issue key (`<issue text out>.slot`, example_conf#1599) and the
      title (`<issue text out>.title`), and prints `budget_exempt=1` for an
      efficiency:orchestrator issue, else `budget_exempt=0`.
  launch_slot.py ticket <ticket JSON> <issue text out> <ticket:<id>>
      The same outputs for a store-only ticket (config#2439): refuses a ticket that is not open, is
      held or needs the owner; its slot section names the ticket and sends the Resolution to the store.
  launch_slot.py ticket-repo <ticket JSON>
      Prints the owner/repo a store-only ticket belongs to.
  launch_slot.py directives <effective directives JSON> <issue text> <directives out> <owner/repo> <number>
      Writes the "Directives that bear on this issue" section to <directives out> (example_conf#1791):
      the directives' `ordering` entries and live `standing_orders` entries (config#2524) that name this
      issue or an issue its text refers to, verbatim, with the rule that they outrank the issue text.
      Writes an empty file when no entry matches.
  launch_slot.py worker-model <effective directives JSON>
      Prints the worker model a new slot takes when --model is not passed (example_conf#1835): the live
      `worker_model_default` directive, else haiku (directives v134: slots run Haiku only, no end date;
      example_conf#1854). Exits 1 on a malformed directive, so nothing launches. LAUNCH_SLOT_NOW (ISO date-time with
      an offset) replaces the clock, for tests.
  launch_slot.py emit <field>=<value>...
      Prints the assigned line and the two launch steps (the caller has already assigned the issue,
      example_conf#1747). Fields: repo number title model flow host orchestrator
      scratch (0|1) project_id environment_id brief_file request_id budget_exempt (0|1),
      and opencode_model (the id, when model is opencode) and model_note (config#2285).

Every failure prints `launch-slot: <message>` on stderr and exits 1.
"""

import json
import os
import re
import shlex
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "hooks"))
from directives_effective import (  # noqa: E402
    live_antigravity_fallback,
    live_provider_order,
    live_standing_orders,
    live_worker_model_default,
    worker_model_default_problems,
)

MODELS = {"haiku": "claude-haiku-5-5", "sonnet": "claude-sonnet-5-6", "opus": "claude-opus-5-6"}
CLAUDE_API_MODELS = {
    "haiku": "anthropic/claude-haiku-5-5",
    "sonnet": "anthropic/claude-sonnet-5-6",
    "opus": "anthropic/claude-opus-5-6",
}
# Antigravity Gemini pool only (config#2784). The order is the owner's fallback order, not price:
# Neon first, then Hydrogen, then Carbon. API list prices do not match Antigravity quota burn
# (that rate is unpublished), so the order is never derived from price (config#2791).
# Claude/GPT models on Antigravity are the owner's manual pool and never launched for slot workers.
ANTIGRAVITY_GEMINI_MODELS = ("gemini-4-neon", "gemini-4-hydrogen", "gemini-4-carbon")
ANTIGRAVITY_DEFAULT_MODEL = ANTIGRAVITY_GEMINI_MODELS[0]
ANTIGRAVITY_GEMINI_RE = re.compile(r"^gemini-[a-z0-9][a-z0-9._-]*$", re.IGNORECASE)
PROBE_MAX_AGE_SECONDS = 30 * 60
EXHOSTA_HAIKU_BAR_RE = re.compile(
    r"(?:"
    r"\bexhosta\b[^.;\n]*\bstays?\s+on\s+(?:claude|haiku|claude\s+haiku)\b"
    r"|\b(?:no|not|never|do\s+not|don'?t)\b[^.;\n]*\b(?:antigravity|gemini)\b[^.;\n]*\bexhosta\b"
    r"|\bexhosta\b[^.;\n]*\b(?:no|not|never|bar(?:red)?|exclude[ds]?)\b[^.;\n]*\b(?:antigravity|gemini)\b"
    r")",
    re.IGNORECASE,
)
ISSUE_AG_BAR_RE = re.compile(
    r"(?:"
    r"\b(?:no|not|never|do\s+not|don'?t|bar(?:red)?|skip|exclude[ds]?|avoid)\b[^.;\n]*\b(?:antigravity|gemini)\b"
    r"|\b(?:antigravity|gemini)\b[^.;\n]*\b(?:bar(?:red)?|disallowed|forbidden|not\s+allowed)\b"
    r"|\bstays?\s+on\s+(?:claude|haiku|sonnet|opus|opencode|claude-api)\b"
    r")",
    re.IGNORECASE,
)


def fail(message):
    print(f"launch-slot: {message}", file=sys.stderr)
    return 1


def slot_section(key, repo, number, url):
    return (
        "## This slot's issue\n\n"
        f"Issue: `{key}` ([{key}]({url})).\n\n"
        "Use these exact values wherever the brief says `#N`, `<owner/repo>#<N>` or `issue`. "
        "Never guess or infer the owner or the number: a repo can have moved owner, and "
        "loop-state refuses a write keyed on the old one.\n\n"
        f"- Every commit message: `Refs #{number}`.\n"
        f"- `slot_report` and `slot_await_ci` `issue`: `{key}`.\n"
        f"- `verify-claim.sh resolution {key}`.\n"
        f"- `gh` calls on this issue: `-R {repo}`.\n"
    )


FIX_TITLE_RE = re.compile(r"^fix(\([^)]*\))?!?:", re.IGNORECASE)
BUG_LABELS = {"type:bug", "bug"}
SLOT_REF_RE = re.compile(r"^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([1-9][0-9]*)$")
TICKET_REF_RE = re.compile(r"^ticket:[a-z0-9][a-z0-9-]*$")
RENAMED_REPOS = {"example_conf": "config"}


def is_bug_data(data):
    """True when a `gh issue view` JSON dict, or a store ticket, represents a bug: `type:bug` or `bug` label,
    `Bug` issueType, a `fix:` title, or a store ticket of type fix (matches hooks/backlog-labels.py, config#1947)."""
    labels = {str(label.get("name")).lower() for label in data.get("labels") or [] if isinstance(label, dict)}
    issue_type = (data.get("issueType") or {}).get("name") if isinstance(data.get("issueType"), dict) else ""
    title = str(data.get("title") or "")
    store_type = str(data.get("type") or "").lower()
    return bool(labels & BUG_LABELS) or issue_type == "Bug" or bool(FIX_TITLE_RE.match(title)) or store_type in {"fix", "bug"}


def ticket_slot_section(key, repo):
    return (
        "## This slot's issue\n\n"
        f"Issue: `{key}`: a store-only ticket in {repo}. It has no GitHub issue, so it has no issue number, "
        "and its text lives in a private store.\n\n"
        "Use these exact values wherever the brief says `#N`, `<owner/repo>#<N>` or `issue`.\n\n"
        "- Commit messages and the PR body carry no issue reference: there is no `Refs #N` for a store-only "
        "ticket. Keep them free of the ticket's id and text.\n"
        f"- `slot_report` and `slot_await_ci` `issue`: `{key}`.\n"
        f"- The Resolution is a comment on the ticket, not on GitHub: `hooks/ticket_store.py comment {key} "
        "--body-file <file>`, then `hooks/ticket_store.py verify-resolution " + key + "`.\n"
        f"- Leave the ticket open. Do not run `hooks/ticket_store.py close`; the orchestrator closes it.\n"
        f"- `gh` calls: only for the PR, with `-R {repo}`.\n"
    )


def fold_ref(ref):
    """Normalise repo rename (example_conf -> config) and lowercase owner for comparing slot refs."""
    match = SLOT_REF_RE.match(ref.strip())
    if not match:
        return ref.strip().lower()
    repo, number = match.group(1), match.group(2)
    owner, _, name = repo.partition("/")
    return f"{owner.lower()}/{RENAMED_REPOS.get(name, name)}#{number}"


def trusted_logins():
    """The lower-cased logins of hooks/trusted-issue-authors.json. Raises when it cannot be read."""
    path = Path(__file__).resolve().parent.parent / "hooks" / "trusted-issue-authors.json"
    logins = json.loads(path.read_text(encoding="utf-8"))["trusted_authors"]
    return {str(login).lower() for login in logins}


def issue(argv):
    source, target, repo, number = argv
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the issue ({exc})")
    login = str((data.get("author") or {}).get("login") or "").lower()
    if login not in trusted_logins():
        return fail("the issue author is not in hooks/trusted-issue-authors.json, so its text cannot brief a worker")
    title = str(data.get("title") or "").strip()
    body = str(data.get("body") or "")
    if not title or not body.strip():
        return fail("the issue has no title or no body, so there is no issue text to give the worker")
    labels = {str(label.get("name")) for label in data.get("labels") or [] if isinstance(label, dict)}
    with open(target, "w", encoding="utf-8", newline="") as handle:
        handle.write(f"# {title}\n\n{body}\n")
    url = str(data.get("url") or "").strip() or f"https://github.com/{repo}/issues/{number}"
    with open(target + ".slot", "w", encoding="utf-8", newline="") as handle:
        handle.write(slot_section(f"{repo}#{number}", repo, number, url))
    print("budget_exempt=" + ("1" if "efficiency:orchestrator" in labels else "0"))
    with open(target + ".title", "w", encoding="utf-8", newline="") as handle:
        handle.write(title)
    with open(target + ".is_bug", "w", encoding="utf-8", newline="") as handle:
        handle.write("1" if is_bug_data(data) else "0")
    return 0


def ticket(argv):
    """Write the brief's issue text, slot section, title and bug flag for a store-only ticket, and print
    budget_exempt. Refuses a ticket that is not open, is held or needs the owner."""
    source, target, key = argv
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the ticket ({exc})")
    if not isinstance(data, dict):
        return fail(f"the ticket {key} is not a ticket record; nothing is launched")
    if data.get("state") != "open":
        return fail(f"{key} is {data.get('state')}, not open; nothing is launched")
    if data.get("held") is True:
        return fail(f"{key} is held; nothing is launched")
    if data.get("needs_owner") is True:
        return fail(f"{key} needs the owner; nothing is launched")
    title = str(data.get("title") or "").strip()
    body = str(data.get("body") or "")
    if not title or not body.strip():
        return fail(f"{key} has no title or no body, so there is no ticket text to give the worker")
    with open(target, "w", encoding="utf-8", newline="") as handle:
        handle.write(f"# {title}\n\n{body}\n")
    with open(target + ".slot", "w", encoding="utf-8", newline="") as handle:
        handle.write(ticket_slot_section(key, str(data.get("repo") or "")))
    with open(target + ".title", "w", encoding="utf-8", newline="") as handle:
        handle.write(title)
    with open(target + ".is_bug", "w", encoding="utf-8", newline="") as handle:
        handle.write("1" if is_bug_data(data) else "0")
    print("budget_exempt=" + ("1" if data.get("budget_exempt") is True else "0"))
    return 0


def ticket_repo(argv):
    """Print the `owner/repo` a store-only ticket belongs to."""
    source = argv[0]
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the ticket ({exc})")
    repo = data.get("repo") if isinstance(data, dict) else None
    if not isinstance(repo, str) or not SLOT_REF_RE.match(f"{repo}#1"):
        return fail("the ticket names no owner/repo, so its project cannot be chosen; nothing is launched")
    print(repo)
    return 0


def running_slots(argv):
    """Print `<repo> <number>` (or `<ticket key> ticket`) for each `state == "running"` slot other than the
    target: `<repo> <number>`, or a single `ticket:<id>` argument."""
    source = argv[0]
    target_key = argv[1] if len(argv) == 2 else f"{argv[1]}#{argv[2]}"
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the running slots ({exc})")
    slots = data.get("slots") if isinstance(data, dict) else None
    if not isinstance(slots, list):
        return fail("running slots JSON has no slots list")
    target = fold_ref(target_key)
    for slot in slots:
        if not isinstance(slot, dict) or slot.get("state") != "running":
            continue
        ref = slot.get("issue")
        if not isinstance(ref, str):
            continue
        if TICKET_REF_RE.match(ref.strip()):
            if ref.strip() != target:
                print(f"{ref.strip()} ticket")
            continue
        match = SLOT_REF_RE.match(ref.strip())
        if not match or fold_ref(ref) == target:
            continue
        print(f"{match.group(1)} {match.group(2)}")
    return 0


def is_bug_cmd(argv):
    """Exit 0 when the `gh issue view` JSON file is a bug, 1 when not, 2 on read error."""
    source = argv[0]
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        fail(f"cannot read slot issue ({exc})")
        return 2
    return 0 if is_bug_data(data) else 1


URL_REF = re.compile(r"github\.com/[\w.-]+/([\w.-]+)/(?:issues|pull)/(\d+)(?!\d)")
HASH_REF = re.compile(r"(?<![\w.#/-])(?:[\w.-]+/)?([A-Za-z][\w.-]*)#(\d+)(?!\d)")
SLASH_REF = re.compile(r"(?<![\w./-])([A-Za-z][\w.-]*)/(\d+)(?![\d/\w])")
BARE_REF = re.compile(r"(?<![\w&#/-])#(\d+)(?!\d)")
NOT_A_REPO = {"issues", "pull", "pulls"}


def issue_refs(text, own_repo=None):
    """The (repo name, number) pairs a text names: a github.com issue or PR URL, `[owner/]repo#N`,
    the link text `repo/N`, and, when own_repo is given, a bare `#N` of that repo. The owner is
    ignored: a repo moves between owners (example_conf#1599)."""
    refs = {(m.group(1), int(m.group(2))) for m in URL_REF.finditer(text)}
    refs |= {(m.group(1), int(m.group(2))) for m in HASH_REF.finditer(text)}
    refs |= {(m.group(1), int(m.group(2))) for m in SLASH_REF.finditer(text) if m.group(1) not in NOT_A_REPO}
    if own_repo:
        refs |= {(own_repo, int(m.group(1))) for m in BARE_REF.finditer(text)}
    return refs


def directives_section(entries):
    lines = [
        "## Directives that bear on this issue",
        "",
        "These entries of the AFK loop's directives (`ordering` and `standing_orders`) are the owner's standing orders, read when "
        "this slot was launched. Each names this issue or an issue its text refers to. They outrank the "
        "issue text: where an entry lifts, waives or overrides a gate, hold or block the issue text states, "
        "that gate is lifted, and you do not park the slot on it. Where an entry holds or blocks the issue, "
        "stop and report it. Name the entry you applied, with its owner quote, in your first comment on "
        "the issue.",
        "",
    ]
    lines += [f"{index}. {entry}" for index, entry in enumerate(entries, 1)]
    return "\n".join(lines) + "\n"


def standing_order_line(entry):
    return f'{entry["order"].strip()} (owner quote: "{entry["owner_quote"].strip()}")'


def directives(argv):
    source, issue_text, target, repo, number = argv
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
            ordering = data.get("ordering") or []
        with open(issue_text, encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, ValueError, AttributeError) as exc:
        return fail(f"cannot read the directives or the issue text ({exc})")
    if not isinstance(ordering, list):
        return fail("the directives' ordering is not a list")
    repo_name = repo.split("/", 1)[1]
    ticket_key = None if number.isdigit() else number
    wanted = issue_refs(text, own_repo=repo_name) | ({(repo_name, int(number))} if ticket_key is None else set())

    def names_issue(entry_text):
        return bool(issue_refs(entry_text) & wanted) or bool(ticket_key and ticket_key in entry_text)

    matched = [e.strip() for e in ordering if isinstance(e, str) and names_issue(e)]
    matched += [
        standing_order_line(entry) for entry in live_standing_orders(data, clock_now())
        if names_issue(entry["order"])
    ]
    with open(target, "w", encoding="utf-8", newline="") as handle:
        handle.write(directives_section(matched) if matched else "")
    return 0


def block(language, text):
    return f"```{language}\n{text}\n```"


# Owner, 20 Dec 2026 16:30 AEDT: slot workers run the cheapest allowed model at its
# lowest reasoning level on every provider (config#2571). Claude on claudeAgent takes
# `effort: low`. OpenCode-backed instances (opencode, claude-api, Token Pass) take
# `variant: low` only when the model supports it (config#2596): a model with no `low`
# variant gets no variant, so the launch does not fail on an unsupported option.
REASONING_LOW = "low"
VARIANTS_FILE = Path(__file__).resolve().parent / "opencode-model-variants.json"


def supported_variants(model_id):
    """The supported reasoning variant names for `model_id`, or None when unknown.

    Reads scripts/opencode-model-variants.json (LAUNCH_SLOT_MODEL_VARIANTS_FILE overrides it).
    An unknown model returns None so the caller can omit the variant rather than guess.
    """
    source = Path(os.environ.get("LAUNCH_SLOT_MODEL_VARIANTS_FILE") or VARIANTS_FILE)
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    value = data.get(model_id)
    if isinstance(value, list) and all(isinstance(item, str) for item in value):
        return value
    return None


def reasoning_options(model_id):
    """The options dict for an OpenCode-backed model: {"variant": "low"} when supported, else {}.

    config#2596: some free models (e.g. opencode/flint-v1.1-free) do not offer `low`, and an
    unsupported variant fails the launch. Omit the variant when `low` is not in the model's
    supported list (or the list is unknown), so the launch uses the model's default."""
    variants = supported_variants(model_id)
    if variants is None:
        return {}
    if REASONING_LOW in variants:
        return {"variant": REASONING_LOW}
    return {}


def model_selection(fields):
    """(model id, modelSelection, slot_provider) for a launch: a Claude model on claudeAgent
    with effort low, an Antigravity Gemini-pool model on antigravity with effort low (config#2784),
    an anthropic/* Claude model on the OpenCode-backed claude-api instance with variant low when
    supported (config#2426, config#2596), an opencode model with variant low when supported
    (config#2285, config#2596), or a Token Pass gateway model with variant low when supported."""
    if fields["model"] == "antigravity":
        model_id = fields.get("antigravity_model") or ANTIGRAVITY_DEFAULT_MODEL
        selection = {"instanceId": "antigravity", "model": model_id,
                     "options": {"effort": REASONING_LOW}}
        return model_id, selection, "antigravity"
    if fields["model"] == "opencode":
        model_id = fields.get("opencode_model", "")
        selection = {"instanceId": "opencode", "model": model_id,
                     "options": reasoning_options(model_id)}
        return model_id, selection, None
    if fields["model"] == "vercel":
        model_id = fields.get("opencode_model", "")
        selection = {"instanceId": "opencode-token-pass", "model": model_id,
                     "options": reasoning_options(model_id)}
        return model_id, selection, "vercel"
    if fields["model"] == "claude-api":
        tier = fields.get("claude_api_tier") or "haiku"
        model_id = CLAUDE_API_MODELS[tier]
        selection = {"instanceId": "claude-api", "model": model_id,
                     "options": reasoning_options(model_id)}
        return model_id, selection, "claude-api"
    model_id = MODELS[fields["model"]]
    selection = {"instanceId": "claudeAgent", "model": model_id,
                 "options": {"effort": REASONING_LOW}}
    return model_id, selection, None


def _quote_remote_path(path):
    """Quote a path for a remote shell while keeping leading `~/` unquoted so the remote shell expands it."""
    if path.startswith("~/"):
        return "~/" + shlex.quote(path[2:])
    return shlex.quote(path)


BRIEF_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+$")


def remote_save_cmd(argv):
    """Print the remote shell command that saves stdin as `<brief_name>.md` and prints its absolute path (config#2787)."""
    brief_name = argv[0]
    remote_brief_dir = argv[1] if len(argv) > 1 else ""
    if not BRIEF_NAME_RE.fullmatch(brief_name):
        return fail(f"unsafe brief filename '{brief_name}'")
    if not remote_brief_dir:
        dir_expr = '"$HOME/.argus/loop-wake/briefs"'
    elif remote_brief_dir.startswith("~/"):
        dir_expr = '"$HOME/"' + shlex.quote(remote_brief_dir[2:])
    else:
        dir_expr = shlex.quote(remote_brief_dir)
    file_name = f"{brief_name}.md"
    tmp_name = f".{brief_name}.tmp.$$"
    print(
        f'd={dir_expr}; mkdir -p "$d" || exit 1; tmp="$d/{tmp_name}"; '
        f'if cat > "$tmp" && mv -f "$tmp" "$d/{file_name}"; then printf "%s\\n" "$d/{file_name}"; '
        f'else rm -f "$tmp"; exit 1; fi'
    )
    return 0


def file_launch_step(fields, launch, selection):
    """Section 1 on the file route (config#2238, config#2787): one bash call that hands the saved brief
    to the opener (locally, or over ssh to exhosta), so the brief is never copied through the model.
    The opener starts the thread on a worktree off origin/main, as the inline JSON does; it sends no
    clientRequestId, so a lost reply is checked on t3_thread_list before any retry."""
    args = [
        "--project-id", launch["projectId"],
        "--title", launch["title"],
        "--prompt-file", fields["saved_brief"],
        "--model", json.dumps(selection, ensure_ascii=False),
        "--base-ref", "main", "--from-origin",
        "--label", f"launch-slot {fields.get('slot_key') or fields['repo'] + '#' + str(fields['number'])}",
    ]
    remote_ssh = fields.get("remote_ssh", "")
    if remote_ssh:
        remote_line = " ".join(["bash", _quote_remote_path(fields["opener"])] + [shlex.quote(part) for part in args])
        ssh_bin = shlex.split(fields.get("remote_ssh_bin") or "ssh")
        line = " ".join(shlex.quote(part) for part in ssh_bin + [remote_ssh, remote_line])
        check_hint = (
            "check t3_thread_list (with environmentId) for the title before a retry."
            if fields.get("environment_id")
            else "check t3_thread_list for the title before a retry."
        )
    else:
        command = ["bash", fields["opener"]] + args
        line = " ".join(shlex.quote(part) for part in command)
        check_hint = "check t3_thread_list for the title before a retry."
    return (
        "## 1. Launch on the file route (run this bash call; do not copy the brief)\n\n"
        + block("bash", line)
        + "\n\nIt prints one line, `created<TAB><title><TAB><threadId>`. Put that threadId in slot_start. "
        f'If the call exits 2 ("no reply"), the thread may have landed: {check_hint} '
        "The opener starts the worker in full-access runtime mode.\n"
    )


SLOT_WORKERS_GROUP_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "slot-workers-group.json")


def group_step(fields):
    """Step 3: put the worker in the Workers thread group (config#2733). The id and name live only in the JSON file."""
    with open(SLOT_WORKERS_GROUP_FILE, encoding="utf-8") as handle:
        group = json.load(handle)
    workers = group["groups"]["workers"]
    arguments = {"action": "group", "threadId": "<threadId from step 1>", "group": {"id": workers["id"], "name": workers["name"]}}
    if fields.get("environment_id"):
        arguments["environmentId"] = fields["environment_id"]
    return (
        "## 3. t3_thread_group (arguments, after step 1 returns the thread id)\n\n"
        "A failed call is reported in the tick's status errors and does not undo the launch.\n\n"
        + block("json", json.dumps(arguments, indent=2, ensure_ascii=False))
    )


def emit(argv):
    fields = dict(item.partition("=")[::2] for item in argv)
    with open(fields["brief_file"], encoding="utf-8", newline="") as handle:
        brief = handle.read()
    repo_name = fields["repo"].split("/", 1)[1]
    is_ticket = fields.get("ticket") == "1"
    slot_key = fields.get("slot_key") or f"{fields['repo']}#{fields['number']}"
    title_prefix = f"{repo_name} " if is_ticket else f"{repo_name}/{fields['number']} "
    launch = {"title": f"{title_prefix}{fields['title']}"}
    if fields.get("environment_id"):
        launch["environmentId"] = fields["environment_id"]
    if fields.get("project_id"):
        launch["projectId"] = fields["project_id"]
    model_id, selection, slot_provider = model_selection(fields)
    launch["modelSelection"] = selection
    if fields["scratch"] == "1":
        launch["scratch"] = True
    else:
        launch["workspaceStrategy"] = {"type": "worktree", "baseRef": "main", "startFromOrigin": True}
    launch["clientRequestId"] = fields["request_id"]
    launch["message"] = brief
    file_route = fields.get("route") == "file"
    slot = {
        "issue": slot_key,
        "thread_id": "<threadId from the created line of the opener>" if file_route
        else "<threadId from the t3_thread_launch result>",
        "caller_thread_id": fields["orchestrator"],
        "host": fields["host"],
        "model": model_id,
    }
    if slot_provider:
        slot["provider"] = slot_provider
    if fields["budget_exempt"] == "1":
        slot["budget_exempt"] = True
    note = fields.get("model_note", "")
    choices = f"## Choices\n\nflow: {fields['flow']}, model: {model_id}, host: {fields['host']}, " \
        f"workspace: {'scratch' if fields['scratch'] == '1' else 'worktree off origin/main'}\n"
    if note:
        choices += f"\n{note}\n"
    if file_route:
        launch_step = file_launch_step(fields, launch, selection)
    else:
        launch_step = "## 1. t3_thread_launch (arguments)\n\n" + block("json", json.dumps(launch, indent=2, ensure_ascii=False)) + "\n"
    assigned = (
        f"## Assigned\n\nNo GitHub issue to assign: {slot_key} is a store-only ticket.\n"
        if is_ticket
        else f"## Assigned\n\nAssigned deanjstone to {fields['repo']}#{fields['number']}: launch-slot.sh made the call "
        "(example_conf#1747), so there is no assign command to run.\n"
    )
    out = [
        choices,
        assigned,
        launch_step,
        "## 2. slot_start (arguments, after the launch returns the thread id)\n\n"
        + block("json", json.dumps(slot, indent=2, ensure_ascii=False)),
        group_step(fields),
    ]
    sys.stdout.write("\n".join(out) + "\n")
    return 0


def worker_model(argv):
    source = argv[0]
    try:
        with open(source, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the directives ({exc})")
    problems = worker_model_default_problems(data)
    if problems:
        return fail("; ".join(problems) + ", so nothing is launched")
    now = clock_now()
    live = live_worker_model_default(data, now)
    if live:
        print(live)
    elif (live_provider_order(data, now) or {}).get("provider") == "antigravity":
        print("antigravity")
    elif prefers_opencode(data):
        print("opencode")
    else:
        print("haiku")
    return 0


def _parse_iso(value):
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo is not None else None


def _antigravity_probe_status(probe_data, now, requested_model=""):
    """Read Antigravity Gemini-pool probe health from provider-probe.json or tick-read summary (config#2784).

    Gemini pool only: Claude/GPT rows on Antigravity never make Gemini ok and never block Gemini.
    Matches launch_blockers.py (config#2627): a fresh reading with no ok Gemini model blocks; a
    missing or >30-minute stale reading does not block.
    """
    if not isinstance(probe_data, dict):
        return {"status": "missing", "ok_models": [], "picked": ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}

    if isinstance(probe_data.get("results"), list):
        top_checked = _parse_iso(probe_data.get("checked_at"))
        ag_rows = [row for row in probe_data["results"]
                   if isinstance(row, dict) and row.get("provider") == "antigravity"]
        if not ag_rows:
            return {"status": "missing", "ok_models": [], "picked": ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}
        gemini_rows = [row for row in ag_rows
                       if isinstance(row.get("model"), str) and ANTIGRAVITY_GEMINI_RE.match(row["model"])]
        if not gemini_rows:
            if top_checked is not None and (now - top_checked).total_seconds() <= PROBE_MAX_AGE_SECONDS:
                return {"status": "blocked", "ok_models": [], "picked": "",
                        "reason": "provider probe has no ok Gemini model"}
            return {"status": "stale", "ok_models": [], "picked": ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}
        fresh_rows = []
        for row in gemini_rows:
            ts = _parse_iso(row.get("checked_at")) or top_checked
            if ts is None:
                continue
            age = (now - ts).total_seconds()
            if age <= PROBE_MAX_AGE_SECONDS:
                fresh_rows.append(row)
        if not fresh_rows:
            return {"status": "stale", "ok_models": [], "picked": ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}

        ok_set = {row["model"] for row in fresh_rows if row.get("result") == "ok"}
        ordered_ok = [m for m in ANTIGRAVITY_GEMINI_MODELS if m in ok_set]
        ordered_ok += [row["model"] for row in fresh_rows
                       if row.get("result") == "ok" and row["model"] not in ordered_ok]
        if requested_model:
            for row in fresh_rows:
                if row["model"] == requested_model and row.get("result") != "ok":
                    state = row.get("result") or "unavailable"
                    detail = (row.get("reason") or "").strip()
                    suffix = f" ({detail})" if detail else ""
                    return {"status": "blocked", "ok_models": ordered_ok, "picked": "",
                            "reason": f"provider probe {state} for {requested_model}{suffix}"}
            return {"status": "ok" if requested_model in ok_set else "missing",
                    "ok_models": ordered_ok, "picked": requested_model, "reason": ""}

        if ordered_ok:
            return {"status": "ok", "ok_models": ordered_ok, "picked": ordered_ok[0], "reason": ""}

        first = fresh_rows[0]
        state = first.get("result") or "unavailable"
        detail = (first.get("reason") or "").strip()
        suffix = f"; {first['model']}: {detail}" if detail else ""
        return {"status": "blocked", "ok_models": [], "picked": "",
                "reason": f"provider probe {state} (no ok Gemini model{suffix})"}

    providers = probe_data.get("providers")
    if isinstance(providers, dict) and isinstance(providers.get("antigravity"), dict):
        entry = providers["antigravity"]
        age = entry.get("age_seconds")
        if not isinstance(age, (int, float)) or isinstance(age, bool) or age > PROBE_MAX_AGE_SECONDS:
            return {"status": "stale", "ok_models": [], "picked": requested_model or ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}
        if entry.get("state") == "ok":
            return {"status": "ok", "ok_models": [requested_model or ANTIGRAVITY_DEFAULT_MODEL],
                    "picked": requested_model or ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}
        checked = entry.get("checked_at") or "time unknown"
        return {"status": "blocked", "ok_models": [], "picked": "",
                "reason": f"provider probe {entry.get('state') or 'down'} (checked {checked})"}

    return {"status": "missing", "ok_models": [], "picked": requested_model or ANTIGRAVITY_DEFAULT_MODEL, "reason": ""}


def _antigravity_provider_blocked(providers, now, from_blockers=False):
    """(blocked, reason, note) for Antigravity Gemini pool from providers status or launch-blockers.json (config#2784)."""
    if not isinstance(providers, dict):
        return False, None, ""
    entry = providers.get("antigravity")
    if not isinstance(entry, dict):
        return False, None, ""

    if from_blockers or entry.get("status") in ("allowed", "blocked"):
        if entry.get("status") == "blocked":
            reasons = entry.get("reasons")
            if isinstance(reasons, list):
                provider_details = [
                    str(item.get("detail")) for item in reasons
                    if isinstance(item, dict) and item.get("code") in ("headroom", "provider_out", "probe_down")
                    and item.get("detail")
                ]
                if provider_details:
                    return True, "; ".join(provider_details), ""
                return False, None, ""
            reason = entry.get("reason") or "blocked"
            return True, str(reason), ""
        return False, None, ""

    pools = entry.get("pools") if isinstance(entry.get("pools"), dict) else None
    gemini_pool = pools.get("gemini") if pools and isinstance(pools.get("gemini"), dict) else None
    view = gemini_pool if gemini_pool is not None else entry

    out_until = entry.get("out_until") or view.get("out_until")
    if _future_iso(out_until, now):
        return True, f"provider out (retry_after until {out_until})", ""

    line = view.get("line") if isinstance(view.get("line"), str) else None
    if line is None and isinstance(view.get("rung"), str):
        line = view.get("rung")
    if line in ("no_new_slots", "gate_only"):
        return True, f"headroom line {line} ({_headroom_figure('antigravity', view)})", ""

    out_reason = view.get("out_reason") or entry.get("out_reason")
    if isinstance(out_reason, str) and out_reason:
        if out_reason == "headroom":
            return True, f"headroom line {line or 'blocked'} ({_headroom_figure('antigravity', view)})", ""
        return True, f"provider out ({out_reason})", ""

    if view.get("in_routing") is False or view.get("routable") is False:
        return True, "provider out (not routable)", ""
    if gemini_pool is None and (entry.get("in_routing") is False or entry.get("routable") is False):
        return True, "provider out (not routable)", ""

    used = view.get("used_percent")
    if isinstance(used, (int, float)) and not isinstance(used, bool) and used >= 100:
        return True, f"quota exhausted ({used:g}% used)", ""

    if _headroom(view) is not None or line is not None:
        return False, None, f"headroom {_headroom_figure('antigravity', view)}"
    return False, None, ""


def _path_under_aquila(project_dir):
    if not project_dir or not project_dir.strip():
        return False
    home = os.environ.get("HOME") or os.path.expanduser("~")
    aquila_abs = os.path.abspath(os.path.join(home, "aquila"))
    aquila_real = os.path.realpath(aquila_abs)
    expanded = os.path.expanduser(project_dir.strip())
    for candidate, root in ((os.path.abspath(expanded), aquila_abs),
                            (os.path.realpath(expanded), aquila_real)):
        if candidate == root or candidate.startswith(root + os.sep):
            return True
    return False


def _antigravity_bar_reason(data, now, repo, number, host, project_dir):
    """Why Antigravity (Gemini) is barred for this launch/issue, or None (config#2784)."""
    if _path_under_aquila(project_dir):
        return "owner-chat folder bar: Gemini workers must not run at or below ~/aquila"

    texts = []
    if isinstance(data, dict):
        texts += [entry["order"] for entry in live_standing_orders(data, now)]
        texts += [entry for entry in (data.get("ordering") or []) if isinstance(entry, str)]

    if host == "exhosta":
        for text in texts:
            for sentence in re.split(r"[.;\n]+", text):
                if EXHOSTA_HAIKU_BAR_RE.search(sentence):
                    return "barred for host exhosta by standing order (stays on Claude Haiku)"

    repo_name = repo.split("/", 1)[1] if "/" in repo else repo
    ticket_key = None if (number and number.isdigit()) else (number or None)
    wanted = {(repo_name, int(number))} if (ticket_key is None and number and number.isdigit()) else set()
    slot_key = ticket_key or (f"{repo}#{number}" if repo and number else repo)

    for text in texts:
        for sentence in re.split(r"[.;\n]+", text):
            names_this = bool(issue_refs(sentence) & wanted) or bool(ticket_key and ticket_key in sentence)
            if names_this and ISSUE_AG_BAR_RE.search(sentence):
                return f"barred for {slot_key} by live directive"
    return None


def resolve_antigravity(argv):
    """Resolve model selection, Antigravity availability, and live owner provider order (config#2784)."""
    fields = dict(item.partition("=")[::2] for item in argv)
    directives_file = fields.get("directives_file", "")
    requested = fields.get("requested_model", "")
    ag_model = fields.get("antigravity_model", "")
    repo = fields.get("repo", "")
    number = fields.get("number", "")
    host = fields.get("host", "hstb")
    project_dir = fields.get("project_dir", "")
    providers_file = fields.get("providers_file", "")
    providers_is_blockers = fields.get("providers_is_blockers") == "1"
    probe_file = fields.get("probe_file", "")
    probe_explicit = fields.get("probe_explicit") == "1"

    try:
        with open(directives_file, encoding="utf-8") as handle:
            directives_data = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read the directives ({exc})")
    problems = worker_model_default_problems(directives_data)
    if problems:
        return fail("; ".join(problems) + ", so nothing is launched")

    now = clock_now()
    live_wmd = live_worker_model_default(directives_data, now)
    provider_order = live_provider_order(directives_data, now)
    directive_orders_ag = bool(provider_order and provider_order.get("provider") == "antigravity")
    ag_fallback = live_antigravity_fallback(directives_data, now)
    if live_wmd and live_wmd != "antigravity":
        normal_default = live_wmd
    elif prefers_opencode(directives_data):
        normal_default = "opencode"
    else:
        normal_default = "haiku"
    live_default = "antigravity" if directive_orders_ag else normal_default

    if requested == "antigravity" and ag_model and not ANTIGRAVITY_GEMINI_RE.match(ag_model):
        print(json.dumps({
            "action": "refuse",
            "model": requested,
            "antigravity_model": "",
            "live_default": live_default,
            "directive_orders_antigravity": directive_orders_ag,
            "antigravity_fallback": ag_fallback,
            "antigravity_available": False,
            "picked_antigravity_model": "",
            "reason": f"--model antigravity:{ag_model} is not in the Gemini pool (Gemini pool only; do not use Antigravity Claude/GPT models)",
            "note": "",
        }))
        return 0

    probe_data = None
    if probe_file:
        try:
            with open(probe_file, encoding="utf-8") as handle:
                probe_data = json.load(handle)
        except (OSError, ValueError) as exc:
            if probe_explicit:
                return fail(f"cannot read provider probe ({exc})")

    providers_map = None
    if providers_file:
        try:
            with open(providers_file, encoding="utf-8") as handle:
                raw_providers = json.load(handle)
        except (OSError, ValueError) as exc:
            if not providers_is_blockers:
                return fail(f"cannot read providers status ({exc})")
            raw_providers = None
        if raw_providers is not None:
            providers_map = _extract_providers_map(raw_providers)
            if providers_map is None and not providers_is_blockers:
                return fail("providers status must be a JSON object")

    bar_reason = _antigravity_bar_reason(directives_data, now, repo, number, host, project_dir)
    prov_blocked, prov_reason, prov_note = _antigravity_provider_blocked(
        providers_map, now, from_blockers=providers_is_blockers
    )
    probe_status = _antigravity_probe_status(probe_data, now, requested_model=ag_model if requested == "antigravity" else "")
    probe_reason = probe_status["reason"] if probe_status["status"] == "blocked" else None

    unavail_reason = bar_reason or (prov_reason if prov_blocked else None) or probe_reason
    ag_available = unavail_reason is None
    picked_model = ag_model or probe_status.get("picked") or ANTIGRAVITY_DEFAULT_MODEL

    def emit_result(action, model, picked="", reason="", note=""):
        print(json.dumps({
            "action": action,
            "model": model,
            "antigravity_model": picked,
            "live_default": live_default,
            "directive_orders_antigravity": directive_orders_ag,
            "antigravity_fallback": ag_fallback,
            "antigravity_available": ag_available,
            "picked_antigravity_model": picked_model if ag_available else "",
            "reason": reason,
            "note": note,
        }))
        return 0

    if requested == "antigravity":
        if not ag_available:
            return emit_result("refuse", requested, reason=f"--model antigravity refused: {unavail_reason}")
        detail = f"; {prov_note}" if prov_note else ""
        return emit_result("use_antigravity", "antigravity", picked=picked_model,
                           note=f"antigravity: {picked_model} (Gemini pool{detail}).")

    if not requested:
        if directive_orders_ag:
            if ag_available:
                detail = f", {prov_note}" if prov_note else ""
                return emit_result(
                    "use_antigravity", "antigravity", picked=picked_model,
                    note=f"antigravity: chosen by live directive ({provider_order['source']}); model {picked_model}{detail}.",
                )
            return emit_result(
                "normal", normal_default,
                note=f"antigravity: refused ({unavail_reason}); normal order applies.",
            )
        return emit_result("normal", normal_default)

    if requested in ("opencode", "haiku", "claude-api"):
        if directive_orders_ag:
            if ag_available:
                return emit_result(
                    "refuse", requested,
                    reason=(f"--model {requested} is refused while a live directive ({provider_order['source']}) "
                            f"orders antigravity first and antigravity is available (Gemini pool, {picked_model}); "
                            "omit --model or pass --model antigravity"),
                )
            return emit_result(
                "keep", requested,
                note=f"antigravity: skipped ({unavail_reason}); proceeding with --model {requested}.",
            )
        return emit_result("keep", requested)

    return emit_result("keep", requested)


def prefers_opencode(data):
    """True when a live `ordering` entry says slots prefer opencode (the owner's "Slots prefer opencode", v267;
    config#2285). A worker_model_default, when live, still wins."""
    ordering = data.get("ordering") or []
    return any(isinstance(entry, str) and "slots prefer opencode" in entry.lower() for entry in ordering)


def clock_now():
    override = os.environ.get("LAUNCH_SLOT_NOW")
    if not override:
        return datetime.now(timezone.utc)
    try:
        parsed = datetime.fromisoformat(override.replace("Z", "+00:00"))
    except ValueError:
        parsed = None
    if parsed is None or parsed.tzinfo is None:
        raise SystemExit(f"launch-slot: LAUNCH_SLOT_NOW must be an ISO date-time with an offset, got '{override}'")
    return parsed


def _extract_providers_map(data):
    """Accept status_read (`pressure.providers`), budget-signals (`providers`), or a raw providers map."""
    if not isinstance(data, dict):
        return None
    if isinstance(data.get("pressure"), dict) and isinstance(data["pressure"].get("providers"), dict):
        return data["pressure"]["providers"]
    if isinstance(data.get("providers"), dict):
        return data["providers"]
    return data


def _future_iso(value, now):
    if not isinstance(value, str) or not value.strip():
        return False
    try:
        parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return False
    if parsed.tzinfo is None:
        return False
    return parsed > now


def _claude_max_out(entry, now):
    """True when Claude on the Max login is out of routing or low_remaining (config#2421)."""
    if not isinstance(entry, dict):
        return False, None
    out_reason = entry.get("out_reason")
    if isinstance(out_reason, str) and out_reason:
        return True, out_reason
    if entry.get("in_routing") is False or entry.get("routable") is False:
        return True, "out"
    used = entry.get("used_percent")
    if isinstance(used, (int, float)) and not isinstance(used, bool) and used > 90:
        return True, f"low_remaining ({used:g}% used)"
    if _future_iso(entry.get("out_until"), now):
        return True, f"retry_after ({entry['out_until']})"
    return False, None


def _claude_api_blocked(entry, now):
    """True when claude-api has reached its monthly credit cap or out_until (no weekly pace, config#2421)."""
    if not isinstance(entry, dict):
        return False, None
    used_usd = entry.get("used_usd")
    cap_usd = entry.get("cap_usd")
    if (isinstance(used_usd, (int, float)) and not isinstance(used_usd, bool)
            and isinstance(cap_usd, (int, float)) and not isinstance(cap_usd, bool)
            and cap_usd > 0 and used_usd >= cap_usd):
        return True, f"monthly credit cap reached (${used_usd:g}/${cap_usd:g})"
    used = entry.get("used_percent")
    if isinstance(used, (int, float)) and not isinstance(used, bool) and used >= 100:
        return True, f"monthly credit cap reached ({used:g}%)"
    if _future_iso(entry.get("out_until"), now):
        return True, f"monthly credit cap / out until {entry['out_until']}"
    out_reason = entry.get("out_reason")
    if isinstance(out_reason, str) and out_reason and out_reason != "pace":
        return True, f"monthly credit cap ({out_reason})"
    error = entry.get("error")
    if isinstance(error, str) and error.strip():
        return True, f"local credit check error ({error.strip()})"
    if entry.get("in_routing") is False or entry.get("routable") is False:
        return True, "monthly credit cap reached (not routable)"
    return False, None


def _headroom(entry):
    """The provider's headroom figure in points, or None when it carries none (config#2512)."""
    if not isinstance(entry, dict):
        return None
    value = entry.get("headroom")
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return None


def _line_allows(entry, tier):
    """True when the provider's headroom line allows a new start on this model tier (config#2512).

    normal (or no line) allows any tier; no_opus allows Sonnet or Haiku only; no_new_slots and
    gate_only allow no new start. A provider with no line is treated as normal.
    """
    line = entry.get("line") if isinstance(entry, dict) else None
    if line in (None, "normal"):
        return True
    if line == "no_opus":
        return tier != "opus"
    return False


def _headroom_figure(name, entry):
    headroom = _headroom(entry)
    line = entry.get("line") if isinstance(entry, dict) else None
    figure = "n/a" if headroom is None else f"{headroom:+g}"
    return f"{name} {figure} ({line or 'unknown'})"


def _paid_period_over(entry, now):
    """True when the Token Pass paid period named in the reading has ended (Refs #2568)."""
    paid = entry.get("paid_until")
    if not isinstance(paid, str) or not paid.strip():
        return False, None
    try:
        parsed = datetime.fromisoformat(paid.strip().replace("Z", "+00:00"))
    except ValueError:
        return False, None
    if parsed.tzinfo is None:
        return False, None
    if parsed <= now:
        return True, paid.strip()
    return False, None


def _vercel_blocked(entry, now):
    """(blocked, reason) for the Token Pass gateway from its provider reading (Refs #2568).

    The gateway is only taken by name (`--model vercel`), never a default or a fallback, so a
    blocked reading stops the launch instead of routing it elsewhere: an exhausted allowance
    (USD 20 list price per 5 hours), a 429 mark (`out_until`), a paid period that has ended, or
    a reading that failed. No `vercel` entry is no status, not a negative one: the launch's own
    loop-state-afk check still guards the route.
    """
    if not isinstance(entry, dict):
        return False, None
    if _future_iso(entry.get("out_until"), now):
        return True, f"429 mark, retry_after ({entry['out_until']})"
    used_usd = entry.get("used_usd")
    cap_usd = entry.get("cap_usd")
    if (isinstance(used_usd, (int, float)) and not isinstance(used_usd, bool)
            and isinstance(cap_usd, (int, float)) and not isinstance(cap_usd, bool)
            and cap_usd > 0 and used_usd >= cap_usd):
        return True, f"5-hour allowance exhausted (${used_usd:g}/${cap_usd:g})"
    used = entry.get("used_percent")
    if isinstance(used, (int, float)) and not isinstance(used, bool) and used >= 100:
        return True, f"allowance exhausted ({used:g}%)"
    paid_over, paid = _paid_period_over(entry, now)
    if paid_over:
        return True, f"paid period ended {paid}"
    error = entry.get("error")
    if isinstance(error, str) and error.strip():
        return True, f"gateway reading error ({error.strip()})"
    if entry.get("routable") is False:
        return True, "not routable"
    return False, None


def route_vercel(argv):
    """`route-vercel <providers.json>`: refuse a Token Pass launch the gateway's reading blocks (Refs #2568).

    Prints JSON `{route: "keep"|"stop", reason: str, note: str}`. The tick passes the budget-signals
    providers output as `--providers-file`; `keep` carries the allowance figure in the note, so the
    slot note records the reading the launch was taken under.
    """
    source = argv[0]
    try:
        with open(source, encoding="utf-8") as handle:
            raw = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read providers status ({exc})")
    providers = _extract_providers_map(raw)
    if providers is None:
        return fail("providers status must be a JSON object")
    entry = providers.get("vercel")
    blocked, reason = _vercel_blocked(entry, clock_now())
    if blocked:
        print(json.dumps({"route": "stop", "reason": reason, "note": ""}))
        return 0
    note = "vercel: no local allowance reading"
    if isinstance(entry, dict):
        used_usd = entry.get("used_usd")
        cap_usd = entry.get("cap_usd")
        if (isinstance(used_usd, (int, float)) and not isinstance(used_usd, bool)
                and isinstance(cap_usd, (int, float)) and not isinstance(cap_usd, bool)):
            note = f"vercel: allowance ${used_usd:g}/${cap_usd:g} per 5 hours in window"
    print(json.dumps({"route": "keep", "reason": "", "note": note}))
    return 0


def route_claude(argv):
    """Choose between claudeAgent and claude-api from provider status (config#2421, config#2512).

    Prints JSON `{route: "keep"|"claude-api"|"stop", note: str, reason: str}`. Free models
    (opencode) are kept first and never gated by these lines. For a Claude worker, among the
    providers the model tier and repo rules allow and that are under their headroom lines,
    the one with the lowest headroom figure (most room) wins; the figures and the choice go
    in the slot note. Stops new starts when neither candidate is under its line or cap.
    """
    source, requested_model = argv
    try:
        with open(source, encoding="utf-8") as handle:
            raw = json.load(handle)
    except (OSError, ValueError) as exc:
        return fail(f"cannot read providers status ({exc})")
    providers = _extract_providers_map(raw)
    if providers is None:
        return fail("providers status must be a JSON object")
    now = clock_now()
    api_entry = providers.get("claude-api")
    api_blocked, api_reason = _claude_api_blocked(api_entry, now)
    if requested_model == "claude-api":
        if api_blocked:
            print(json.dumps({"route": "stop", "reason": f"claude-api {api_reason}", "note": ""}))
        else:
            print(json.dumps({"route": "keep", "reason": "", "note": ""}))
        return 0
    if requested_model not in MODELS:
        print(json.dumps({"route": "keep", "reason": "", "note": ""}))
        return 0
    claude_entry = providers.get("claude")
    max_out, max_reason = _claude_max_out(claude_entry, now)
    claude_reason = max_reason if max_out else None
    if claude_reason is None and not _line_allows(claude_entry, requested_model):
        claude_reason = f"headroom line {claude_entry.get('line')} ({_headroom_figure('claude', claude_entry)})"
    api_reason = f"blocked ({api_reason})" if api_blocked else (
        None if _line_allows(api_entry, requested_model)
        else f"headroom line {api_entry.get('line')} ({_headroom_figure('claude-api', api_entry)})"
    )
    if api_entry is None:
        api_reason = "no claude-api status"
    if claude_reason is None and api_reason is None and _headroom(claude_entry) is None and _headroom(api_entry) is None:
        print(json.dumps({"route": "keep", "reason": "", "note": ""}))
        return 0
    candidates = []
    if claude_reason is None:
        candidates.append(("keep", claude_entry))
    if api_reason is None:
        candidates.append(("claude-api", api_entry))
    if not candidates:
        print(json.dumps({
            "route": "stop",
            "reason": f"no provider under its headroom line: claude {claude_reason}; claude-api {api_reason}",
            "note": "",
        }))
        return 0
    # Lowest headroom figure (most room) wins; a provider with no figure sorts after one that has one.
    candidates.sort(key=lambda item: (1, 0.0) if _headroom(item[1]) is None else (0, _headroom(item[1])))
    choice, _ = candidates[0]
    figures = f"headroom {_headroom_figure('claude', claude_entry)}, {_headroom_figure('claude-api', api_entry)}"
    if choice == "claude-api":
        why = f"Claude Max is {claude_reason}; " if max_out else ""
        note = (f"claude-api: {why}{figures}; chose claude-api (most room)."
                if max_out or claude_reason else f"claude-api: {figures}; chose claude-api (most room).")
    else:
        note = f"{figures}; chose claude (most room)."
    print(json.dumps({"route": choice, "reason": "", "note": note}))
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "issue" and len(argv) == 6:
        return issue(argv[2:])
    if len(argv) >= 2 and argv[1] == "directives" and len(argv) == 7:
        return directives(argv[2:])
    if len(argv) == 3 and argv[1] == "worker-model":
        return worker_model(argv[2:])
    if len(argv) >= 2 and argv[1] == "resolve-antigravity":
        return resolve_antigravity(argv[2:])
    if len(argv) == 4 and argv[1] == "route-claude":
        return route_claude(argv[2:])
    if len(argv) == 3 and argv[1] == "route-vercel":
        return route_vercel(argv[2:])
    if len(argv) in (4, 5) and argv[1] == "running-slots":
        return running_slots(argv[2:])
    if len(argv) == 5 and argv[1] == "ticket":
        return ticket(argv[2:])
    if len(argv) == 3 and argv[1] == "ticket-repo":
        return ticket_repo(argv[2:])
    if len(argv) == 3 and argv[1] == "is-bug":
        return is_bug_cmd(argv[2:])
    if len(argv) in (3, 4) and argv[1] == "remote-save-cmd":
        return remote_save_cmd(argv[2:])
    if len(argv) >= 2 and argv[1] == "emit":
        return emit(argv[2:])
    return fail("bad arguments to launch_slot.py")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
