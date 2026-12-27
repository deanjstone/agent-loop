"""Does a range of changed paths change anything that deploys? (example_conf#1560, shared with #1554)

  deploy_benefit.py < paths      one path per line on stdin

Exit 0 when at least one path would change a deployed thing, 1 when every path is CI,
test or README only (or there are no paths): promoting such a range changes nothing on a
host, so no promotion flag is worth raising. Standard library only.

`has_deploy_benefit(paths)` is the function itself, for tick-prep's `unflagged` step
(example_conf#1554) to import, so the rule lives in one place.
"""

import re
import sys

TEST_DIRECTORIES = {"test", "tests", "__tests__", "spec", "specs"}
TEST_FILE = re.compile(r"(\.(test|spec)\.[^/]+|_test\.[^/]+|^test_[^/]+)$", re.IGNORECASE)
README_FILE = re.compile(r"^readme(\.[a-z0-9]+)?$", re.IGNORECASE)


def is_ci_test_or_readme(path):
    """True for a path under .github/, in a test directory, a test file, or a README."""
    parts = path.strip().split("/")
    name = parts[-1]
    if parts[0] == ".github":
        return True
    if any(part in TEST_DIRECTORIES for part in parts[:-1]):
        return True
    return bool(TEST_FILE.search(name) or README_FILE.match(name))


def has_deploy_benefit(paths):
    return any(not is_ci_test_or_readme(path) for path in paths if path.strip())


def main():
    paths = [line for line in sys.stdin.read().splitlines() if line.strip()]
    return 0 if has_deploy_benefit(paths) else 1


if __name__ == "__main__":
    sys.exit(main())
