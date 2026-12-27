#!/usr/bin/env python3
"""Generate labels/labels.json and docs/reference/labels.md from labels/labels.yml.

labels/labels.yml is the one source of truth for every label in every repo
(example_conf#1313, decision D6). hooks/backlog-labels.py is standard-library only and
cannot read YAML, so it reads the committed labels/labels.json this script builds.
docs/reference/labels.md is the human table. Both outputs are committed, not build
artifacts, and --check fails when either no longer matches the YAML, the way
`compose.sh --check` does for the instruction files.

Usage:
  python3 scripts/compose_labels.py            # regenerate in place
  python3 scripts/compose_labels.py --check    # exit 1 if a committed copy is stale

The file is validated first, and nothing is written when it has an error. The schema is
described in the header of labels/labels.yml. Needs PyYAML (python3-yaml), as
tests/check_skills.py does.
"""
import json
import re
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    print("compose_labels.py needs PyYAML (python3-yaml / pip install pyyaml)")
    sys.exit(2)

REPO = Path(__file__).resolve().parent.parent
SOURCE = Path("labels/labels.yml")
JSON_OUT = Path("labels/labels.json")
DOC_OUT = Path("docs/reference/labels.md")
REGEN = "python3 scripts/compose_labels.py"

TARGETS = ("issues", "prs", "both")
REQUIRED = ("issues", "none")
NAME = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
COLOUR = re.compile(r"^[0-9a-f]{6}$")
DESCRIPTION_MAX = 100  # GitHub's limit on a label description

FAMILY_KEYS = {"description", "exclusive", "required", "waived_when", "target", "labels", "color", "per_repo"}
LABEL_KEYS = {"color", "description", "display", "previously", "title_prefix"}
STANDALONE_KEYS = {"color", "description", "target", "previously"}
EXTRA_KEYS = {"color", "description"}
AREA_KEYS = {"description", "previously"}
RESERVED_KEYS = {"values"}
TOP_KEYS = {"version", "families", "standalone", "reserved", "retired", "repos"}


class UniqueKeyLoader(yaml.SafeLoader):
    """safe_load that rejects a repeated mapping key instead of keeping the last one."""


def _construct_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise yaml.constructor.ConstructorError(
                None, None, "duplicate key %r" % (key,), key_node.start_mark)
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


UniqueKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping)


class Problems:
    def __init__(self):
        self.items = []

    def add(self, message):
        self.items.append(message)


def check_keys(problems, where, mapping, allowed):
    for key in mapping:
        if key not in allowed:
            problems.add("%s: unknown key '%s'" % (where, key))


def check_label(problems, name, spec, allowed, require_colour=True):
    """Shared field checks for one label. `spec` is the label's mapping."""
    if not isinstance(spec, dict):
        problems.add("%s: must be a mapping" % name)
        return False
    check_keys(problems, name, spec, allowed)
    colour = spec.get("color")
    if require_colour and not (isinstance(colour, str) and COLOUR.match(colour)):
        problems.add("%s: colour must be six lowercase hex digits in quotes, got %r" % (name, colour))
    description = spec.get("description")
    if not isinstance(description, str) or not description.strip():
        problems.add("%s: description must be a non-empty string" % name)
    elif len(description) > DESCRIPTION_MAX:
        problems.add("%s: description is %d characters, GitHub allows %d" % (name, len(description), DESCRIPTION_MAX))
    previously = spec.get("previously", [])
    if not isinstance(previously, list) or not all(isinstance(p, str) and p for p in previously):
        problems.add("%s: previously must be a list of label names" % name)
    for key in ("display", "title_prefix"):
        if key in spec and not (isinstance(spec[key], str) and spec[key]):
            problems.add("%s: %s must be a non-empty string" % (name, key))
    if "target" in spec and spec["target"] not in TARGETS:
        problems.add("%s: target must be one of %s" % (name, ", ".join(TARGETS)))
    return True


def load(root):
    path = root / SOURCE
    if not path.is_file():
        raise SystemExit("ERROR: %s not found" % SOURCE)
    try:
        data = yaml.load(path.read_text(encoding="utf-8"), Loader=UniqueKeyLoader)
    except yaml.YAMLError as err:
        raise SystemExit("ERROR: %s does not parse: %s" % (SOURCE, str(err).replace("\n", " ")))
    if not isinstance(data, dict):
        raise SystemExit("ERROR: %s must be a mapping" % SOURCE)
    return data


def build(data):
    """Validate `data` and return the JSON-ready document, or raise SystemExit listing every problem."""
    problems = Problems()
    check_keys(problems, SOURCE, data, TOP_KEYS)
    if data.get("version") != 1:
        problems.add("version must be 1")

    families, labels, aliases = {}, {}, {}
    seen_names = {}  # every current name -> where it was declared

    def declare(name, where):
        if name in seen_names:
            problems.add("%s: declared twice (%s and %s)" % (name, seen_names[name], where))
        seen_names[name] = where

    def alias(old, new, scope_aliases, where):
        if old in scope_aliases:
            problems.add('previously "%s" is on both %s and %s' % (old, scope_aliases[old], new))
        scope_aliases[old] = new

    for fam, spec in (data.get("families") or {}).items():
        if not isinstance(spec, dict) or not NAME.match(str(fam)):
            problems.add("family %s: must be a lower-case name with a mapping" % fam)
            continue
        check_keys(problems, "family %s" % fam, spec, FAMILY_KEYS)
        if not isinstance(spec.get("description"), str) or not spec["description"].strip():
            problems.add("family %s: description must be a non-empty string" % fam)
        if not isinstance(spec.get("exclusive"), bool):
            problems.add("family %s: exclusive must be true or false" % fam)
        if spec.get("required") not in REQUIRED:
            problems.add("family %s: required must be one of %s" % (fam, ", ".join(REQUIRED)))
        if spec.get("target") not in TARGETS:
            problems.add("family %s: target must be one of %s" % (fam, ", ".join(TARGETS)))
        waived = spec.get("waived_when", [])
        if not isinstance(waived, list):
            problems.add("family %s: waived_when must be a list" % fam)
            waived = []
        per_repo = spec.get("per_repo", False)
        if not isinstance(per_repo, bool):
            problems.add("family %s: per_repo must be true or false" % fam)
        if per_repo and not (isinstance(spec.get("color"), str) and COLOUR.match(spec["color"])):
            problems.add("family %s: a per_repo family needs a color for its values" % fam)
        if per_repo and spec.get("labels"):
            problems.add("family %s: a per_repo family declares its values under repos, not labels" % fam)
        if not per_repo and "color" in spec:
            problems.add("family %s: color belongs on a per_repo family; give each label its own" % fam)
        if not per_repo and not spec.get("labels"):
            problems.add("family %s: declares no labels" % fam)
        names = []
        for value, label in (spec.get("labels") or {}).items():
            if not NAME.match(str(value)):
                problems.add("family %s: value %r must be lower case with hyphens" % (fam, value))
                continue
            name = "%s:%s" % (fam, value)
            if not check_label(problems, name, label, LABEL_KEYS):
                continue
            declare(name, "family " + fam)
            for old in label.get("previously", []) or []:
                alias(old, name, aliases, name)
            labels[name] = {"family": fam, "color": label.get("color"), "description": label.get("description")}
            for key in ("display", "title_prefix"):
                if key in label:
                    labels[name][key] = label[key]
            labels[name]["target"] = spec.get("target")
            labels[name]["previously"] = list(label.get("previously", []) or [])
            names.append(name)
        families[fam] = {
            "description": spec.get("description"),
            "exclusive": spec.get("exclusive"),
            "required": spec.get("required"),
            "waived_when": list(waived),
            "target": spec.get("target"),
            "per_repo": per_repo,
            "labels": names,
        }

    for name, spec in (data.get("standalone") or {}).items():
        if not check_label(problems, name, spec, STANDALONE_KEYS):
            continue
        if ":" in str(name):
            problems.add("%s: a standalone label has no family prefix" % name)
        if spec.get("target") not in TARGETS:
            problems.add("%s: target must be one of %s" % (name, ", ".join(TARGETS)))
        declare(name, "standalone")
        for old in spec.get("previously", []) or []:
            alias(old, name, aliases, name)
        labels[name] = {"family": None, "color": spec.get("color"), "description": spec.get("description"),
                        "target": spec.get("target"), "previously": list(spec.get("previously", []) or [])}

    for fam in families.values():
        for name in fam["waived_when"]:
            if name not in labels:
                problems.add('waived_when "%s": names no declared label' % name)

    reserved = {}
    for fam, spec in (data.get("reserved") or {}).items():
        if fam in families:
            problems.add('reserved "%s": is also a declared family' % fam)
        check_keys(problems, "reserved %s" % fam, spec if isinstance(spec, dict) else {}, RESERVED_KEYS)
        values = spec.get("values") if isinstance(spec, dict) else None
        if not isinstance(values, list) or not all(isinstance(v, str) and NAME.match(v) for v in values):
            problems.add("reserved %s: values must be a list of lower-case names" % fam)
            continue
        reserved[fam] = list(values)

    retired = data.get("retired") or []
    if not isinstance(retired, list) or not all(isinstance(r, str) and r for r in retired):
        problems.add("retired must be a list of label names")
        retired = []
    for name in retired:
        if name in labels:
            problems.add('retired "%s": is a live label' % name)

    repos = {}
    for repo, spec in (data.get("repos") or {}).items():
        spec = spec or {}
        check_keys(problems, "repos.%s" % repo, spec, {"area", "extras"})
        repo_labels, repo_aliases = {}, {}
        area_family = families.get("area")
        for value, area in (spec.get("area") or {}).items():
            if not (area_family and area_family["per_repo"]):
                problems.add("repos.%s.area: the area family is not declared with per_repo: true" % repo)
                break
            if not NAME.match(str(value)):
                problems.add("repos.%s.area: value %r must be lower case with hyphens" % (repo, value))
                continue
            name = "area:%s" % value
            if not check_label(problems, name + " (%s)" % repo, area, AREA_KEYS, require_colour=False):
                continue
            for old in area.get("previously", []) or []:
                alias(old, name, repo_aliases, name)
            repo_labels[name] = {
                "family": "area",
                "color": data["families"]["area"].get("color"),
                "description": area.get("description"),
                "target": area_family["target"],
                "previously": list(area.get("previously", []) or []),
            }
        for extra, label in (spec.get("extras") or {}).items():
            if not check_label(problems, "%s (%s)" % (extra, repo), label, EXTRA_KEYS):
                continue
            repo_labels[extra] = {"family": None, "color": label.get("color"),
                                  "description": label.get("description"), "target": "both", "previously": []}
        repos[repo] = {"labels": repo_labels, "aliases": repo_aliases}

    live = set(labels) | {n for r in repos.values() for n in r["labels"]}
    for old, new in aliases.items():
        if old in live:
            problems.add('previously "%s" (of %s) is also a live label' % (old, new))
        if old in retired:
            problems.add('previously "%s" (of %s) is also retired' % (old, new))
    for repo, info in repos.items():
        for old, new in info["aliases"].items():
            if old in live or old in aliases:
                problems.add('previously "%s" (of %s in %s) is also a live label or a global rename' % (old, new, repo))
            if old in retired:
                problems.add('previously "%s" (of %s in %s) is also retired' % (old, new, repo))

    if problems.items:
        raise SystemExit("\n".join("ERROR: " + p for p in problems.items))

    return {
        "version": 1,
        "generated_by": "%s from labels/labels.yml; do not edit" % REGEN,
        "families": families,
        "labels": labels,
        "aliases": aliases,
        "reserved": reserved,
        "retired": list(retired),
        "repos": repos,
    }


def render_json(doc):
    return json.dumps(doc, indent=2, ensure_ascii=False) + "\n"


def code(text):
    return "`%s`" % text


def table(header, rows):
    out = ["| " + " | ".join(header) + " |", "|" + "|".join("---" for _ in header) + "|"]
    for row in rows:
        out.append("| " + " | ".join(str(cell).replace("|", "\\|") for cell in row) + " |")
    return out


def render_doc(doc):
    lines = [
        "---",
        "summary: Every label in every repo, its colour, description, rules and renames, generated from labels/labels.yml.",
        "read_when:",
        "  - Adding, renaming, recolouring or retiring a label",
        "  - Writing a hook, skill or charter line that names a label",
        "  - The label guard (tests/check_labels.py) fails on a label literal",
        "---",
        "",
        "# Labels",
        "",
        "<!-- Generated by %s from labels/labels.yml. Do not edit: change the YAML and re-run it. -->" % REGEN,
        "",
        "Generated by `%s` from `labels/labels.yml`, the one source of truth for every label"
        % REGEN,
        "([example_conf/1313](https://github.com/deanjstone/example_conf/issues/1313)). Edit the YAML, run the",
        "script, commit all three files; `--check` (run by `tests/labels_compose.bats`) fails on a stale copy.",
        "`tests/check_labels.py` fails on a `family:value` label literal that is not listed here.",
        "",
        "Rules: a family is `family:value`, lower case, hyphens inside a value. **Exclusive** means at most one value",
        "of the family on an item. **Required** means set at filing (a missing one is reported by the label sweep,",
        "and `mode` is never guessed). **Target** is where the label applies: issues, pull requests or both. A label",
        "with a `previously` name is *renamed* in place when the old one exists and the new one does not (the",
        "items keep it and no event is written), *merged* when both exist (add the new to each item, delete the",
        "old), *created* when neither does. One colour per family; no colour is shared between families.",
        "",
    ]
    for fam, info in doc["families"].items():
        waived = ", ".join(code(n) for n in info["waived_when"])
        meta = "exclusive: %s · required: %s%s · target: %s" % (
            "yes" if info["exclusive"] else "no",
            info["required"],
            " (waived on %s)" % waived if waived else "",
            info["target"],
        )
        lines += ["## `%s:`" % fam, "", "%s. %s" % (info["description"].rstrip("."), meta), ""]
        if info["per_repo"]:
            lines += ["Values are declared per repo, below.", ""]
            continue
        rows = []
        for name in info["labels"]:
            label = doc["labels"][name]
            rows.append([code(name), code(label["color"]), label["description"],
                         label.get("display", ""), label.get("title_prefix", ""),
                         ", ".join(code(p) for p in label["previously"])])
        lines += table(["Label", "Colour", "Description", "Display", "Title prefix", "Previously"], rows) + [""]
    standalone = [(n, l) for n, l in doc["labels"].items() if l["family"] is None]
    if standalone:
        lines += ["## Standalone labels", ""]
        rows = [[code(n), code(l["color"]), l["description"], l["target"],
                 ", ".join(code(p) for p in l["previously"])] for n, l in standalone]
        lines += table(["Label", "Colour", "Description", "Target", "Previously"], rows) + [""]
    lines += ["## Per-repo labels", ""]
    rows = []
    for repo, info in doc["repos"].items():
        for name, label in info["labels"].items():
            rows.append([repo, code(name), code(label["color"]), label["description"],
                         ", ".join(code(p) for p in label["previously"])])
    lines += table(["Repo", "Label", "Colour", "Description", "Previously"], rows) + [""]
    lines += ["## Reserved", "",
              "Listed so the guard and the sync know them; the sync creates none of these.", ""]
    rows = [[code(fam + ":*"), ", ".join(code("%s:%s" % (fam, v)) for v in values) or "none yet"]
            for fam, values in doc["reserved"].items()]
    lines += table(["Family", "Values it would take"], rows) + [""]
    lines += ["## Retired", "",
              "Readers tolerate these; the sync deletes them after their items are exported.", "",
              ", ".join(code(n) for n in doc["retired"]), ""]
    lines += ["## Renames", "", "Every `previously` name and the label it becomes.", ""]
    rows = [[code(old), code(new), "all repos"] for old, new in doc["aliases"].items()]
    for repo, info in doc["repos"].items():
        rows += [[code(old), code(new), repo] for old, new in info["aliases"].items()]
    lines += table(["Old name", "New name", "Where"], rows) + [""]
    return "\n".join(lines)


def main(argv):
    check = argv[1:] == ["--check"]
    if argv[1:] and not check:
        print("usage: python3 scripts/compose_labels.py [--check]")
        return 2
    try:
        doc = build(load(REPO))
    except SystemExit as err:
        print(err)
        return 1
    outputs = {JSON_OUT: render_json(doc), DOC_OUT: render_doc(doc)}
    stale = []
    for rel, text in outputs.items():
        path = REPO / rel
        current = path.read_text(encoding="utf-8") if path.is_file() else None
        if current == text:
            if not check:
                print("unchanged %s" % rel)
            continue
        if check:
            stale.append(str(rel))
            print("DRIFT %s" % rel)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
            print("wrote %s" % rel)
    if check:
        if stale:
            print("%s is out of date with labels/labels.yml (or was edited directly). Run: %s" % (", ".join(stale), REGEN))
            return 1
        print("labels: up to date")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
