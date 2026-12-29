#!/usr/bin/env python3
"""The shared record of which dates the overnight review has already been handed to a tick (example_conf#1510).

Two hosts can hold the `direction` lease on one night: WSL2, and homelab once it has failed over. Each host's
`wake.seen` is its own, so a date homelab's tick reviewed would be reviewed again when WSL2 comes back and
reclaims the lease. This file is the one both hosts see: `~/.argus/loop-wake/overnight.seen` on homelab, one
`overnight <YYYY-MM-DD>` key per line. homelab reads and writes it locally; WSL2 does the same over ssh to
homelab, the route tick-prep already uses for the session-tasks run log. Reading it fails when homelab cannot
be reached, which tick-prep treats as it treats an unreachable run log.

  overnight_seen.py read --host wsl2|homelab           print every key, one per line
  overnight_seen.py add  --host wsl2|homelab "<key>"   append a key (a no-op when present)

Settings (environment; the test seams):
  TICK_PREP_OVERNIGHT_SEEN  the file homelab reads and writes directly (default ~/.argus/loop-wake/overnight.seen)
  TICK_PREP_SSH, TICK_PREP_SSH_HOMELAB  the ssh command and homelab's alias, as tick-prep.py
"""
import argparse
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

KEY = re.compile(r"^overnight \d{4}-\d{2}-\d{2}$")
REMOTE_FILE = '"$HOME/.argus/loop-wake/overnight.seen"'
SSH_FAILED = 255
TIMEOUT_SECONDS = 30


class SeenError(Exception):
    """The shared record could not be read or written; the message is the reason."""


def local_path():
    return Path(os.environ.get("TICK_PREP_OVERNIGHT_SEEN") or Path.home() / ".argus" / "loop-wake" / "overnight.seen")


def ssh_command(remote):
    ssh = os.environ.get("TICK_PREP_SSH") or "ssh"
    target = os.environ.get("TICK_PREP_SSH_HOMELAB") or "homelab"
    return shlex.split(ssh) + ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", target, remote]


def run_remote(remote):
    try:
        done = subprocess.run(ssh_command(remote), capture_output=True, text=True, check=False, timeout=TIMEOUT_SECONDS)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise SeenError("the shared overnight record could not be reached over ssh: {}".format(exc))
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        reason = "homelab is unreachable over ssh" if done.returncode == SSH_FAILED else "the remote command failed"
        raise SeenError("{}: {}".format(reason, lines[-1] if lines else "exit {}".format(done.returncode)))
    return done.stdout


def parse(text):
    return [line.strip() for line in text.splitlines() if KEY.match(line.strip())]


def read_keys(host):
    """Every handed-over key. [] when the record does not exist yet. Raises SeenError."""
    if host == "homelab":
        try:
            return parse(local_path().read_text())
        except FileNotFoundError:
            return []
        except OSError as exc:
            raise SeenError("the shared overnight record could not be read: {}".format(exc.strerror or exc))
    # `true` keeps a missing file from being a failure: only an ssh that cannot connect is.
    return parse(run_remote("cat {} 2>/dev/null; true".format(REMOTE_FILE)))


def add_key(host, key):
    """Append `key` unless it is there. Raises SeenError (and ValueError for a malformed key)."""
    if not KEY.match(key):
        raise ValueError("not an overnight key: {!r}".format(key))
    if host == "homelab":
        if key in read_keys(host):
            return
        path = local_path()
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            with os.fdopen(fd, "a") as handle:
                handle.write(key + "\n")
        except OSError as exc:
            raise SeenError("the shared overnight record could not be written: {}".format(exc.strerror or exc))
        return
    # The key matched KEY, so it holds nothing the remote shell would act on.
    run_remote('umask 077; mkdir -p "$HOME/.argus/loop-wake"; grep -qxF "{key}" {file} 2>/dev/null || printf "%s\\n" "{key}" >> {file}'
               .format(key=key, file=REMOTE_FILE))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("action", choices=("read", "add"))
    parser.add_argument("key", nargs="?")
    parser.add_argument("--host", choices=("wsl2", "homelab"), required=True)
    args = parser.parse_intermixed_args(argv)
    try:
        if args.action == "read":
            for key in read_keys(args.host):
                print(key)
        else:
            if not args.key:
                print("add needs a key", file=sys.stderr)
                return 64
            add_key(args.host, args.key)
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 64
    except SeenError as exc:
        print(exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
