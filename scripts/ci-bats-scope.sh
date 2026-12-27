#!/usr/bin/env bash
# Decide which Bats files a pull request, or a push to main, needs (example_conf#1139,
# #1198).
#
# Reads changed paths on stdin, one per line. Prints `all` when the whole suite must run,
# else the Bats files to run, one tests/<name>.bats per line, sorted. No output means the
# change touches nothing a test reads.
#
#   git diff --name-only "$base...HEAD" | bash scripts/ci-bats-scope.sh
#
# A Bats file is selected for a changed path when it names the path, or its basename, as
# text, or loads a tests/*.bash helper that does. Beyond that:
#   - an empty list (the diff could not be worked out) runs everything;
#   - so does a change to the workflow, this mapping, its test, the shared Bats helper
#     scripts/lib.sh, which most installer and hook tests load, or scripts/check.sh, which
#     decides how the whole suite runs (example_conf#1309);
#   - so does a path that no Bats file names and no rule below covers: unknown means all;
#   - the instruction-file sources, generated files and skills run the committed-tree
#     guards, which read them by glob and so never name them;
#   - docs/ is read by no suite as a tree, so a page no test names runs nothing.
# The daily full run and a forced push run the whole suite as the backstop for a missed
# dependency. Set CI_BATS_SCOPE_ROOT to point at another tree (the tests do).

set -euo pipefail

root="${CI_BATS_SCOPE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

declare -A selected=()
run_all=0
seen=0

# select <name>: add tests/<name>.bats if it exists in the tree.
select_test() {
    [[ -f "$root/tests/$1.bats" ]] && selected["tests/$1.bats"]=1
    return 0
}

# select_stem <path-base>: add tests/<stem>.bats for scripts/<stem>.ext (a `-` in the stem may
# be a `_` in the test name). Returns 0 when such a file exists, so the caller can count the
# path as covered by it.
select_stem() {
    local stem="${1%.*}"
    [[ -n "$stem" ]] || return 1
    stem="${stem//-/_}"
    [[ -f "$root/tests/$stem.bats" ]] || return 1
    selected["tests/$stem.bats"]=1
}

# select_naming <token>: add every Bats file that contains <token> as text, and every Bats
# file that loads a tests/*.bash helper that contains it (the loop_wake*.bats files share
# one helper that holds their stubs and fixtures, example_conf#1365). Returns 0 when at
# least one file matched.
select_naming() {
    local file helper found=1
    while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        selected["tests/$(basename "$file")"]=1
        found=0
    done < <(grep -lF -- "$1" "$root"/tests/*.bats 2>/dev/null || true)
    while IFS= read -r helper; do
        [[ -n "$helper" ]] || continue
        while IFS= read -r file; do
            [[ -n "$file" ]] || continue
            selected["tests/$(basename "$file")"]=1
            found=0
        done < <(grep -lE -- "^load $(basename "$helper")\$" "$root"/tests/*.bats 2>/dev/null || true)
    done < <(grep -lF -- "$1" "$root"/tests/*.bash 2>/dev/null || true)
    return "$found"
}

while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    seen=1
    base="${path##*/}"
    covered=0
    matched=1

    case "$path" in
        .github/workflows/lint.yml | scripts/ci-bats-scope.sh | tests/ci_bats_scope.bats \
            | tests/test_helper.bash | scripts/lib.sh | scripts/check.sh)
            run_all=1
            continue ;;
    esac

    tokens=("$path")
    case "$base" in
        # Too generic to name one file: the full path still counts.
        CLAUDE.md | AGENTS.md | SKILL.md | README.md | GLOBAL.md | global-CLAUDE.md) ;;
        *) tokens+=("$base") ;;
    esac

    # The label files and every place a label literal may sit are read by the label guard
    # (tests/check_labels.py, example_conf#1322), which globs them and so names none.
    case "$path" in
        labels/* | scripts/compose_labels.py | tests/check_labels.py | tests/fixtures/labels-min.yml \
            | docs/reference/labels.md)
            covered=1
            select_test labels_compose
            select_test check_labels ;;
        hooks/* | docs/* | tests/* | common/* | .github/* | README.md | AGENTS.md | CONTRIBUTING.md \
            | GLOSSARY.md | CHANGELOG.md | scripts/* \
            | envs/*/skills/* | envs/*/charters/* | envs/*/rules/* | envs/*/overlay/* | envs/*/personas/* \
            | envs/*/afk/* | envs/*/bin/* | envs/*/scripts/* | envs/*/systemd/*)
            select_test check_labels ;;
    esac

    case "$path" in
        tests/*.bats)
            covered=1
            select_test "$(basename "$base" .bats)" ;;
        common/* | scripts/compose.sh | envs/*/overlay/* | envs/*/personas/* \
            | envs/*/manifest*.txt | envs/*/header*.md | envs/*/identity.json \
            | envs/*/CLAUDE.md | envs/*/AGENTS.md | envs/*/global-CLAUDE.md | envs/*/GLOBAL.md)
            covered=1
            select_test compose
            select_test agents_md_guards ;;
        envs/*/skills/*)
            covered=1
            select_test check_skills
            skill="${path#envs/*/skills/}"
            skill="${skill%%/*}"
            tokens+=("skills/$skill")
            (( ${#skill} >= 6 )) && tokens+=("$skill") ;;
        docs/*)
            covered=1 ;;
        evals/*)
            covered=1
            select_test agent_evals ;;
        hooks/*-mcp-launch.sh)
            # mcp_launchers.bats globs hooks/*-mcp-launch.sh; it names none of them.
            covered=1
            select_test mcp_launchers ;;
    esac

    # The cases below were once left to the "unknown means all" fallback below, which sent 97%
    # of a week's pushes to the whole suite (example_conf#1593). Each names the tests that read
    # the path, or says none does; select_naming still adds every test that names it.
    case "$path" in
        scripts/* | hooks/* | envs/*/bin/* | envs/*/scripts/*)
            # A script's own test carries its name (launch_slot.py, tests/launch_slot.bats).
            select_stem "$base" && covered=1 ;;
        vendor/agents/*)
            covered=1
            select_naming "vendor/agents/" || true
            # The rendered worker brief is read by every test that loads the brief helper, which
            # names no brief path (config#2194). Select those too.
            select_naming "worker_brief_helper" || true ;;
        tools/anti-slop/*)
            covered=1
            select_test anti_slop
            select_test anti_slop_workflow ;;
        tests/pester/*)
            # Run by the light checks steps of the Lint job, never by Bats.
            covered=1 ;;
        envs/*/systemd/*)
            covered=1
            select_test install_systemd_user_units
            select_test unit_paths ;;
    esac

    # The addendum and render script feed the same rendered brief, so they select its readers too.
    # A separate test, not a case arm: scripts/* above already matches these paths (SC2221).
    if [[ "$path" == scripts/launch-slot-addendum.md || "$path" == scripts/render-brief.sh ]]; then
        covered=1
        select_naming "worker_brief_helper" || true
    fi

    # A path absent from the tree was deleted by the change. Only a test that names it can
    # break, and select_naming below finds those, so nothing else needs the whole suite.
    [[ -e "$root/$path" ]] || covered=1

    for token in "${tokens[@]}"; do
        select_naming "$token" && matched=0
    done

    if (( ! covered && matched )); then
        run_all=1
    fi
done

if (( ! seen || run_all )); then
    echo "all"
else
    printf '%s\n' "${!selected[@]}" | sort | sed '/^$/d'
fi
