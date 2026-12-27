"""Fill the input slots of one vendored brief (scripts/render-brief.sh; agents#13).

  render_brief.py <briefs dir> <profile> <issue file or ''> [<name>=<file>]...

A brief carries one slot per input, each a `{{name}}` line between
`<!-- input:name:begin -->` and `<!-- input:name:end -->`. The value replaces the slot line
verbatim, in one pass, so a value is never scanned for slots again. Standard library only.
Every failure prints `render-brief: <message>` and exits 1, with the same rules as agents'
`render.sh --brief`: the issue text is mandatory and not blank, every declared input is given,
no undeclared or repeated one.
"""

import os
import re
import sys

ISSUE = "issue_text"
SLOT = re.compile(r"<!-- input:([A-Za-z0-9_]+):begin -->\n\{\{\1\}\}\n<!-- input:\1:end -->")


def read(path, label, errors):
    try:
        with open(path, encoding="utf-8", newline="") as handle:
            return handle.read()
    except UnicodeDecodeError:
        errors.append(f"{label} {path} is not valid UTF-8")
    except OSError as exc:
        errors.append(f"{label} {path} is unreadable ({exc})")
    return None


def main(argv):
    briefs, profile, issue_file, input_args = argv[1], argv[2], argv[3], argv[4:]
    errors = []
    available = sorted(name[:-3] for name in os.listdir(briefs) if name.endswith(".md")) if os.path.isdir(briefs) else []
    if "/" in profile or profile not in available:
        print(f"render-brief: no brief for '{profile}' (briefs: {', '.join(available) or 'none'})", file=sys.stderr)
        return 1
    template = read(os.path.join(briefs, profile + ".md"), "brief", errors)
    if template is None:
        print("render-brief: " + errors[0], file=sys.stderr)
        return 1
    declared = [name for name in dict.fromkeys(m.group(1) for m in SLOT.finditer(template))]
    values = {}
    if not issue_file:
        errors.append("the original issue text is a mandatory brief input: pass --issue-file <file>")
    else:
        issue = read(issue_file, "issue file", errors)
        if issue is not None:
            if not issue.strip():
                errors.append(f"the original issue text is a mandatory brief input, and {issue_file} is blank")
            else:
                values[ISSUE] = issue
    if ISSUE not in declared:
        errors.append(f"the brief for {profile} has no {ISSUE} slot")
    extra = [name for name in declared if name != ISSUE]
    seen = set()
    for argument in input_args:
        name, separator, path = argument.partition("=")
        if not separator or not name or not path:
            errors.append(f"--input '{argument}' is not <name>=<file>")
        elif name == ISSUE:
            errors.append("the issue text is passed with --issue-file, not --input")
        elif name not in extra:
            errors.append(f"unknown input '{name}' for {profile} (it declares: {', '.join(extra) or 'only the issue text'})")
        elif name in seen:
            errors.append(f"input '{name}' given twice")
        else:
            seen.add(name)
            content = read(path, f"input {name}", errors)
            if content is not None:
                values[name] = content
    for name in extra:
        if name not in seen:
            errors.append(f"missing input '{name}': {profile} declares it, pass --input {name}=<file>")
    if errors:
        for message in errors:
            print(f"render-brief: {message}", file=sys.stderr)
        return 1
    filled = SLOT.sub(
        lambda m: f"<!-- input:{m.group(1)}:begin -->\n{values[m.group(1)]}\n<!-- input:{m.group(1)}:end -->",
        template,
    )
    sys.stdout.buffer.write(filled.encode("utf-8"))
    return 0


sys.exit(main(sys.argv))
