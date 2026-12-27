"""launch_blockers reads the provider probe, so a down provider is blocked in code (config#2627).

Runs under `python3 -m unittest tests.test_launch_blockers_probe`.
"""
import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "launch_blockers.py"
spec = importlib.util.spec_from_file_location("launch_blockers", SCRIPT)
lb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lb)

CHECKED = "2026-12-21T10:20:00Z"


def probe(state, age_seconds=120):
    return {"state": state, "age_seconds": age_seconds, "checked_at": CHECKED}


def structure(probe_providers):
    return lb.build(providers={}, probe=probe_providers)


class ProbeBlocksAProviderInCode(unittest.TestCase):
    def test_an_unavailable_probe_blocks_the_provider_with_the_probe_time(self):
        built = structure({"opencode": probe("unavailable")})
        entry = built["providers"]["opencode"]
        self.assertEqual(entry["status"], "blocked")
        self.assertEqual(entry["reason_code"], "probe_down")
        self.assertIn(CHECKED, entry["reason"])

    def test_a_probe_with_no_ok_model_is_down(self):
        built = structure({"codex": probe("unavailable", age_seconds=60)})
        self.assertEqual(built["providers"]["codex"]["status"], "blocked")

    def test_an_ok_probe_stays_allowed(self):
        built = structure({"vercel": probe("ok")})
        self.assertEqual(built["providers"]["vercel"]["status"], "allowed")
        self.assertTrue(built["can_start_any"])

    def test_a_probe_older_than_30_minutes_is_stale_and_does_not_block(self):
        built = structure({"opencode": probe("unavailable", age_seconds=lb.PROBE_MAX_AGE_SECONDS + 1)})
        self.assertEqual(built["providers"]["opencode"]["status"], "allowed")

    def test_a_probe_exactly_30_minutes_old_still_counts(self):
        built = structure({"opencode": probe("unavailable", age_seconds=lb.PROBE_MAX_AGE_SECONDS)})
        self.assertEqual(built["providers"]["opencode"]["status"], "blocked")

    def test_a_missing_probe_does_not_block(self):
        built = structure({})
        self.assertEqual(built["providers"]["opencode"]["status"], "allowed")

    def test_a_probe_with_no_age_does_not_block(self):
        built = structure({"opencode": probe("unavailable", age_seconds=None)})
        self.assertEqual(built["providers"]["opencode"]["status"], "allowed")

    def test_the_errors_text_names_the_probe_reason(self):
        built = structure({"opencode": probe("unavailable")})
        self.assertTrue(any("opencode blocked" in line and CHECKED in line for line in built["errors"]), built["errors"])


if __name__ == "__main__":
    unittest.main()


class KiroIsAWorkerProvider(unittest.TestCase):
    def test_a_kiro_probe_with_no_ok_model_blocks_kiro_with_the_probe_time(self):
        built = structure({"kiro": probe("unavailable")})
        entry = built["providers"]["kiro"]
        self.assertEqual(entry["status"], "blocked")
        self.assertEqual(entry["reason_code"], "probe_down")
        self.assertIn(CHECKED, entry["reason"])

    def test_a_kiro_verdict_is_built_when_the_probe_is_missing(self):
        built = structure({})
        self.assertEqual(built["providers"]["kiro"]["status"], "allowed")
