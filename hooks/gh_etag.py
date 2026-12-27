#!/usr/bin/env python3
"""`gh api` GET with conditional requests (example_conf#1726).

GitHub does not count a request against the primary rate limit when it carries a validator and the answer is
`304 Not Modified`, as long as the request is authorized (docs.github.com, "Best practices for using the REST
API": "does not count against your primary rate limit if a 304 response is returned" while "correctly authorized
with an Authorization header"). The loop's polls ask the same questions over and over, so this wraps `gh api`:
the last answer and its ETag are kept on disk, the next call sends `If-None-Match`, and a 304 is answered from
the kept body.

  gh_etag.py api [--paginate] [--slurp] [--jq EXPR] [-H 'Name: value']... <endpoint>     as `gh`, with the cache

and, from Python, `api_get(real, args, env=None)`: (returncode, stdout, stderr), or None when the call is not one
this handles (the caller then runs gh as it always did). Only a plain GET is handled: `-X`, `-f`/`-F`,
`--input`, `-i`, `--template`, `--cache`, `--hostname`, `graphql`, `rate_limit` and anything else it does not
know go straight to gh, unchanged. A call that cannot be parsed falls back to one plain gh call, so the cache can
cost a call, never an answer.

The cache is one file per request (`<dir>/<sha256>.json`, mode 600, the directory mode 700): the ETag, the `next`
page link and the body. The key holds the endpoint, the extra headers and a hash of the token, because an ETag is
not shared between two logins (`Vary: Authorization`). A page is read again whenever GitHub answers 200.

Every HTTP request this makes is one line of `<dir>/requests.log`: {at, caller, status}. It is how a poll's REST
calls are counted (`200` cost one, `304` cost none), and tick-prep copies the totals into its ledger line.

Env:
  GH_ETAG_DIR      the cache directory (default ~/.argus/loop-wake/gh-etag)
  GH_ETAG_REAL_BIN the gh to run, shell-split (default gh)
  GH_ETAG_CALLER   the name written to each log line (default: the script's)
  GH_ETAG_DISABLE  non-empty: every call goes straight to gh
"""
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

LOG_NAME = "requests.log"
LOG_KEEP_LINES = 4000
LOG_TRIM_BYTES = 600_000
TIMEOUT_SECONDS = 120
NEXT_LINK = re.compile(r'<([^>]+)>\s*;\s*rel="next"')

# Flags the cache understands. `-H`/`--header`, `--jq`/`-q` take a value; the rest are switches.
SWITCHES = {"--paginate", "--slurp"}
VALUED = {"--jq": "jq", "-q": "jq", "-H": "header", "--header": "header"}


def cache_dir():
    return Path(os.environ.get("GH_ETAG_DIR") or Path.home() / ".argus" / "loop-wake" / "gh-etag")


def disabled():
    return bool(os.environ.get("GH_ETAG_DISABLE"))


def real_command():
    return shlex.split(os.environ.get("GH_ETAG_REAL_BIN") or "gh")


def parse_args(args):
    """{endpoint, paginate, slurp, jq, headers} for a plain GET, else None. `args` is everything after `api`."""
    spec = {"endpoint": None, "paginate": False, "slurp": False, "jq": None, "headers": []}
    index = 0
    while index < len(args):
        arg = args[index]
        if arg in SWITCHES:
            spec[arg[2:]] = True
        elif arg in VALUED:
            if index + 1 >= len(args):
                return None
            value = args[index + 1]
            if VALUED[arg] == "jq":
                spec["jq"] = value
            else:
                spec["headers"].append(value)
            index += 1
        elif arg.startswith("--jq="):
            spec["jq"] = arg[len("--jq="):]
        elif arg.startswith("-"):
            return None
        elif spec["endpoint"] is None:
            spec["endpoint"] = arg
        else:
            return None
        index += 1
    endpoint = spec["endpoint"]
    if not endpoint or endpoint in ("graphql", "rate_limit") or endpoint.startswith(("graphql", "rate_limit")):
        return None
    if spec["slurp"] and not spec["paginate"]:
        return None
    if any(h.lower().startswith("if-none-match") for h in spec["headers"]):
        return None
    return spec


def token_fingerprint(env):
    token = (env or os.environ).get("GH_TOKEN") or (env or os.environ).get("GITHUB_TOKEN") or ""
    return hashlib.sha256(token.encode()).hexdigest()[:12]


def cache_path(directory, fingerprint, url, headers):
    material = "\0".join([fingerprint, url] + sorted(headers))
    return directory / (hashlib.sha256(material.encode()).hexdigest() + ".json")


def read_cache(path):
    try:
        entry = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    if isinstance(entry, dict) and isinstance(entry.get("etag"), str) and isinstance(entry.get("body"), str):
        return entry
    return None


def write_cache(path, entry):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(path.parent, 0o700)
        temp = path.with_name(path.name + ".%d.tmp" % os.getpid())
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as handle:
            json.dump(entry, handle, separators=(",", ":"))
        os.replace(temp, path)
    except OSError:
        pass


def log_request(directory, status):
    """One line per HTTP request, appended in one write (atomic under PIPE_BUF), the file trimmed when it grows."""
    caller = os.environ.get("GH_ETAG_CALLER") or os.path.basename(sys.argv[0] or "gh_etag")
    line = json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "caller": caller, "status": status},
                      separators=(",", ":")) + "\n"
    path = directory / LOG_NAME
    try:
        directory.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        try:
            os.write(fd, line.encode())
        finally:
            os.close(fd)
        if path.stat().st_size > LOG_TRIM_BYTES:
            lines = path.read_text().splitlines()[-LOG_KEEP_LINES:]
            temp = path.with_name(LOG_NAME + ".%d.tmp" % os.getpid())
            temp.write_text("\n".join(lines) + "\n")
            os.replace(temp, path)
    except OSError:
        pass


def split_response(raw):
    """(status, headers, body) of one `gh api -i` answer, or None when it does not look like one."""
    if not raw.startswith(b"HTTP/"):
        return None
    match = re.search(rb"\r?\n\r?\n", raw)
    # A header-only answer (a 304) may arrive without its closing blank line when something between gh and us
    # trims trailing newlines: the whole text is then the head.
    head, body = (raw[:match.start()], raw[match.end():]) if match else (raw, b"")
    lines = head.decode("utf-8", "replace").splitlines()
    parts = lines[0].split()
    if len(parts) < 2 or not parts[1].isdigit():
        return None
    headers = {}
    for line in lines[1:]:
        name, _, value = line.partition(":")
        headers[name.strip().lower()] = value.strip()
    return int(parts[1]), headers, body.decode("utf-8", "replace")


def fetch(real, url, headers, env, directory, fingerprint):
    """One conditional request. (status, body, next_url, stderr, returncode) with `status` the HTTP status of the
    live answer (304 when the kept body was used), or None when gh's output could not be parsed."""
    path = cache_path(directory, fingerprint, url, headers)
    kept = read_cache(path)
    argv = real + ["api", "-i"]
    for header in headers:
        argv += ["-H", header]
    if kept:
        argv += ["-H", "If-None-Match: " + kept["etag"]]
    argv.append(url)
    try:
        done = subprocess.run(argv, capture_output=True, check=False, timeout=TIMEOUT_SECONDS, env=env)
    except (OSError, subprocess.TimeoutExpired):
        return None
    parsed = split_response(done.stdout)
    if parsed is None:
        return None
    status, response, body = parsed
    stderr = done.stderr.decode("utf-8", "replace")
    log_request(directory, status)
    if status == 304 and kept:
        return 304, kept["body"], kept.get("next"), "", 0
    next_match = NEXT_LINK.search(response.get("link", ""))
    next_url = next_match.group(1) if next_match else None
    if 200 <= status < 300 and done.returncode == 0:
        etag = response.get("etag")
        if etag:
            write_cache(path, {"etag": etag, "body": body, "next": next_url})
        elif kept:
            try:
                path.unlink()
            except OSError:
                pass
    return status, body, next_url, stderr, done.returncode


def apply_jq(expression, text):
    """gh's --jq for one page: raw strings, compact JSON, one result a line. None when jq cannot run."""
    try:
        done = subprocess.run(["jq", "-r", "-c", expression], input=text.encode(), capture_output=True,
                              check=False, timeout=TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.decode("utf-8", "replace") if done.returncode == 0 else None


def assemble(spec, pages):
    """What `gh api` prints for these page bodies: a paginated list is one array, --slurp an array of pages."""
    if spec["jq"] is not None:
        out = []
        for page in pages:
            result = apply_jq(spec["jq"], page)
            if result is None:
                return None
            out.append(result)
        return "".join(out)
    if spec["slurp"]:
        try:
            return json.dumps([json.loads(page) for page in pages], separators=(",", ":"))
        except ValueError:
            return None
    if len(pages) == 1:
        return pages[0]
    try:
        decoded = [json.loads(page) for page in pages]
    except ValueError:
        return None
    if all(isinstance(page, list) for page in decoded):
        return json.dumps([item for page in decoded for item in page], separators=(",", ":"))
    return "\n".join(pages)


def api_get(real, args, env=None, directory=None):
    """(returncode, stdout, stderr) for `gh api <args>` through the cache, or None when the call is not a plain
    GET this handles or its answer could not be parsed (run gh the old way). `real` is the gh command list."""
    if disabled() or not args or args[0] != "api":
        return None
    spec = parse_args(args[1:])
    if spec is None:
        return None
    directory = directory or cache_dir()
    fingerprint = token_fingerprint(env)
    pages, url, errors = [], spec["endpoint"], ""
    while url:
        result = fetch(real, url, spec["headers"], env, directory, fingerprint)
        if result is None:
            return None
        status, body, next_url, stderr, code = result
        if code != 0 or not 200 <= status < 400:
            # An error answer, exactly as gh gives it: the body (when there is one) on stdout, its message on stderr.
            return (code or 1), "".join(pages) + body, stderr
        pages.append(body)
        errors += stderr
        url = next_url if spec["paginate"] else None
    output = assemble(spec, pages)
    if output is None:
        return None
    return 0, output, errors


def main(argv):
    real = real_command()
    result = api_get(real, argv, env=None)
    if result is None:
        os.execvp(real[0], real + argv)
    code, out, err = result
    sys.stdout.write(out)
    sys.stderr.write(err)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
