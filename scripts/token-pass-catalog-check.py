#!/usr/bin/env python3
"""token-pass-catalog-check.py: the Token Pass picker list against the subscription (Refs #2568).

The T3 picker lists whatever the isolated OpenCode instance lists: the models.dev `vercel`
catalog minus the per-model `disabled: true` entries in
envs/hstb/opencode-token-pass/opencode.jsonc. That picker list must equal the Token Pass
subscription list (scripts/token-pass-models.txt, from Vercel's Token Pass docs,
https://vercel.com/docs/ai-gateway/token-pass). This script reports the drift in either
direction, so a catalog that grew (Vercel adds models) or a subscription model the catalog
dropped does not silently widen or narrow the picker:

  - a catalog model that is neither in the subscription list nor disabled: the picker would
    offer it -- add a disable entry in envs/hstb/opencode-token-pass/opencode.jsonc (or, if the
    subscription grew, update scripts/token-pass-models.txt, that config block and
    scripts/provider-probe-models.txt together, citing the docs page);
  - a subscription model that is disabled or missing from the catalog: the picker would not
    offer it -- un-disable it, or drop it from the list when the subscription changed;
  - a disable entry the catalog no longer carries: stale, remove it (printed as a warning).

usage: token-pass-catalog-check.py [--catalog-file <file>] [--config <path>] [--models <path>]
                                   [--opencode <path>] [--json]

Without --catalog-file the catalog is read by running `<opencode> models --standalone` in
scratch XDG dirs holding a minimal policy (deny `*`, allow `vercel`) with a dummy
AI_GATEWAY_API_KEY: the raw models.dev `vercel` catalog with no disables. A catalog file carries
one model id per line, with or without the `vercel/` prefix; `#` starts a comment. `--json`
prints one JSON object instead of lines.

Exit status: 0 when the picker equals the subscription (stale disables only warn), 1 on drift,
2 on a usage error, 3 when the catalog cannot be read.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.realpath(__file__))
ROOT = os.path.dirname(HERE)
DEFAULT_CONFIG = os.path.join(ROOT, "envs", "hstb", "opencode-token-pass", "opencode.jsonc")
DEFAULT_MODELS = os.path.join(HERE, "token-pass-models.txt")
CATALOG_TIMEOUT_SECONDS = 120
PROVIDER = "vercel"


def parse_jsonc(path):
    """The jsonc file as a dict: `//` comments stripped, trailing commas tolerated."""
    with open(path, encoding="utf-8") as handle:
        raw = handle.read()
    clean = "\n".join(line for line in raw.splitlines() if not line.lstrip().startswith("//"))
    clean = re.sub(r",(\s*[}\]])", r"\1", clean)
    return json.loads(clean)


def read_models(path):
    """The subscription list: one model id per line, `#` starts a comment, in file order."""
    models = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line and not line.startswith("#"):
                models.append(line)
    return models


def read_disabled(config_path):
    """The disabled model ids and every models key from the isolated config (empty when absent)."""
    data = parse_jsonc(config_path)
    provider = (data.get("providers") or {}).get(PROVIDER) or {}
    models = provider.get("models") or {}
    disabled = {key for key, value in models.items()
                 if isinstance(value, dict) and value.get("disabled") is True}
    return disabled, set(models)


def read_catalog_file(path):
    """The catalog ids from a file: one per line, `#` comments, vercel/ prefix optional."""
    catalog = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith(f"{PROVIDER}/"):
                line = line[len(f"{PROVIDER}/"):]
            catalog.append(line)
    return catalog


def read_catalog_live(opencode):
    """The raw models.dev vercel catalog: `opencode models --standalone` in scratch XDG dirs.

    The minimal policy (deny `*`, allow `vercel`) leaves the provider's whole catalog listed,
    with no disables applied, so the read is the same file whatever the deployed config does.
    """
    scratch = tempfile.mkdtemp(prefix="token-pass-catalog.")
    config = os.path.join(scratch, "opencode")
    data = os.path.join(scratch, "data")
    state = os.path.join(scratch, "state")
    for directory in (config, data, state):
        os.makedirs(directory, exist_ok=True)
    with open(os.path.join(config, "opencode.jsonc"), "w", encoding="utf-8") as handle:
        handle.write('{\n  "policies": [\n'
                     '    { "action": "provider.use", "resource": "*", "effect": "deny" },\n'
                     f'    {{ "action": "provider.use", "resource": "{PROVIDER}", "effect": "allow" }}\n'
                     '  ]\n}\n')
    env = dict(os.environ)
    env.update({
        "XDG_CONFIG_HOME": config,
        "XDG_DATA_HOME": data,
        "XDG_STATE_HOME": state,
        "AI_GATEWAY_API_KEY": "dummy-catalog-read",
        "MISE_OFFLINE": "1",
    })
    try:
        completed = subprocess.run([opencode, "models", "--standalone"], capture_output=True,
                                   text=True, timeout=CATALOG_TIMEOUT_SECONDS, env=env, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"token-pass-catalog-check: could not read the catalog with {opencode} "
              f"({type(error).__name__})", file=sys.stderr)
        return None
    if completed.returncode != 0:
        first = (completed.stderr or completed.stdout or "").strip().splitlines()
        print(f"token-pass-catalog-check: opencode models exited {completed.returncode}"
              + (f": {first[0]}" if first else ""), file=sys.stderr)
        return None
    prefix = f"{PROVIDER}/"
    return [line.strip()[len(prefix):] for line in completed.stdout.splitlines()
            if line.strip().startswith(prefix)]


def main(argv):
    parser = argparse.ArgumentParser(
        prog="token-pass-catalog-check.py",
        description="The Token Pass picker list against the subscription (Refs #2568).",
    )
    parser.add_argument("--catalog-file", help="read the catalog from a file instead of opencode")
    parser.add_argument("--config", default=DEFAULT_CONFIG,
                        help=f"path of the isolated policy (default {DEFAULT_CONFIG})")
    parser.add_argument("--models", default=DEFAULT_MODELS,
                        help=f"path of the subscription list (default {DEFAULT_MODELS})")
    parser.add_argument("--opencode", default=os.path.join(
        os.path.expanduser("~"), ".local", "bin", "opencode"),
        help="the opencode binary for a live catalog read")
    parser.add_argument("--json", action="store_true", help="print one JSON object")
    args = parser.parse_args(argv)

    for label, path in (("config", args.config), ("models", args.models)):
        if not os.path.isfile(path):
            print(f"token-pass-catalog-check: {label} file not found: {path}", file=sys.stderr)
            return 2
    if args.catalog_file is not None and not os.path.isfile(args.catalog_file):
        print(f"token-pass-catalog-check: catalog file not found: {args.catalog_file}",
              file=sys.stderr)
        return 2

    subscription = read_models(args.models)
    if len(set(subscription)) != len(subscription):
        print("token-pass-catalog-check: the subscription list repeats a model", file=sys.stderr)
        return 2
    try:
        disabled, config_keys = read_disabled(args.config)
    except (OSError, ValueError) as error:
        print(f"token-pass-catalog-check: cannot read the config ({error})", file=sys.stderr)
        return 2

    if args.catalog_file is not None:
        catalog = read_catalog_file(args.catalog_file)
    else:
        if not os.path.isfile(args.opencode):
            print(f"token-pass-catalog-check: no opencode at {args.opencode} "
                  "(pass --catalog-file or --opencode)", file=sys.stderr)
            return 3
        catalog = read_catalog_live(args.opencode)
        if catalog is None:
            return 3

    catalog_set, subscription_set = set(catalog), set(subscription)
    enabled = catalog_set - disabled
    findings = {
        # The picker would offer these: the drift the owner's order guards against.
        "outside_subscription": sorted(enabled - subscription_set),
        # A subscription model the picker would not offer.
        "subscription_unpickable": sorted(subscription_set - enabled),
        "subscription_missing_from_catalog": sorted(subscription_set - catalog_set),
        # Informational: a disable entry with no catalog model behind it.
        "stale_disables": sorted(disabled - catalog_set),
        "disabled_but_subscribed": sorted(disabled & subscription_set),
    }

    if args.json:
        print(json.dumps({
            "catalog": len(catalog_set),
            "subscription": len(subscription_set),
            "disabled": len(disabled),
            "enabled": len(enabled),
            **findings,
        }, indent=2))
    else:
        for model in findings["outside_subscription"]:
            print(f"token-pass-catalog-check: undisabled: {PROVIDER}/{model}: the picker would offer it; it is "
                  f"neither in {args.models} nor disabled in {args.config}. Disable it there, or "
                  "update the subscription list, the config block and the probe list together.")
        for model in findings["subscription_unpickable"]:
            print(f"token-pass-catalog-check: misconfigured: {PROVIDER}/{model} is a subscription model "
                  f"disabled in {args.config}, so the picker would not offer it.")
        for model in findings["subscription_missing_from_catalog"]:
            print(f"token-pass-catalog-check: not offered: {PROVIDER}/{model}, a subscription model the catalog no longer carries; "
                  "from the catalog (the set changed; update the list and cite the docs).")
        for model in findings["stale_disables"]:
            print(f"token-pass-catalog-check: stale disable: {PROVIDER}/{model} (warning): "
                  "the catalog no longer carries it.")
        if not (findings["outside_subscription"] or findings["subscription_unpickable"]
                or findings["subscription_missing_from_catalog"]):
            print(f"token-pass-catalog-check: ok, the picker offers exactly the subscription list: "
                  f"{len(subscription_set)} subscription models, "
                  f"{len(disabled)} disabled, catalog {len(catalog_set)}.")
    blocking = bool(findings["outside_subscription"] or findings["subscription_unpickable"]
                    or findings["subscription_missing_from_catalog"]
                    or findings["disabled_but_subscribed"])
    return 1 if blocking else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))