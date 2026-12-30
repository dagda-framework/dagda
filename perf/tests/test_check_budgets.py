#!/usr/bin/env python3
"""Unit and deliberate-slowdown tests for perf/check_budgets.py (#172).

    python3 perf/tests/test_check_budgets.py
"""
from __future__ import annotations

import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "perf"))

import check_budgets  # noqa: E402


SYNTHETIC_BUDGETS = {
    "format": 1,
    "platforms": {
        "linux-x86_64": {
            "runner": "synthetic-runner",
            "baseline_commit": "0000000",
            "metrics": [
                {
                    "metric": "counter_binary_bytes",
                    "scenario": "build counter",
                    "kind": "count",
                    "baseline": 1000,
                    "limit": 1050,
                    "margin_pct": 5,
                    "unit": "bytes",
                },
                {
                    "metric": "counter_snap_elements",
                    "scenario": "counter --snap",
                    "kind": "exact",
                    "baseline": 2,
                    "limit": 2,
                    "unit": "elements",
                },
                {
                    "metric": "gui_bench_300_scroll_rebuilds",
                    "scenario": "scroll burst",
                    "kind": "count",
                    "baseline": 0,
                    "limit": 1,
                    "margin_add": 1,
                    "unit": "rebuilds",
                },
                {
                    "metric": "counter_cold_start_ms",
                    "scenario": "cold start",
                    "kind": "timing",
                    "baseline": 10.0,
                    "limit": 30.0,
                    "margin_factor": 3.0,
                    "unit": "ms",
                },
            ],
        }
    },
}


class CompareBudgetsTests(unittest.TestCase):
    def test_pass_when_all_metrics_within_budget(self):
        measured = {
            "counter_binary_bytes": 1050,
            "counter_snap_elements": 2,
            "gui_bench_300_scroll_rebuilds": 1,
            "counter_cold_start_ms": 29.5,
        }
        ok, rows, errors = check_budgets.compare_budgets(SYNTHETIC_BUDGETS, "linux-x86_64", measured)
        self.assertTrue(ok, (rows, errors))
        self.assertEqual(errors, [])
        self.assertEqual([r["status"] for r in rows], ["PASS", "PASS", "PASS", "PASS"])
        table = check_budgets.format_table(rows)
        self.assertIn("counter_binary_bytes", table)
        self.assertIn("PASS", table)

    def test_fail_on_count_and_timing_regression(self):
        measured = {
            "counter_binary_bytes": 1051,
            "counter_snap_elements": 2,
            "gui_bench_300_scroll_rebuilds": 5,
            "counter_cold_start_ms": 35.0,
        }
        ok, rows, errors = check_budgets.compare_budgets(SYNTHETIC_BUDGETS, "linux-x86_64", measured)
        self.assertFalse(ok)
        self.assertEqual(errors, [])
        status_by_name = {r["metric"]: r["status"] for r in rows}
        self.assertEqual(status_by_name["counter_binary_bytes"], "FAIL")
        self.assertEqual(status_by_name["counter_snap_elements"], "PASS")
        self.assertEqual(status_by_name["gui_bench_300_scroll_rebuilds"], "FAIL")
        self.assertEqual(status_by_name["counter_cold_start_ms"], "FAIL")

    def test_fail_on_exact_mismatch(self):
        for bad_count in (1, 3):
            with self.subTest(elements=bad_count):
                measured = {
                    "counter_binary_bytes": 1000,
                    "counter_snap_elements": bad_count,
                    "gui_bench_300_scroll_rebuilds": 0,
                    "counter_cold_start_ms": 10.0,
                }
                ok, rows, _ = check_budgets.compare_budgets(SYNTHETIC_BUDGETS, "linux-x86_64", measured)
                self.assertFalse(ok)
                status = {r["metric"]: r["status"] for r in rows}
                self.assertEqual(status["counter_snap_elements"], "FAIL")

    def test_fail_on_missing_metric(self):
        measured = {
            "counter_binary_bytes": 1000,
            "counter_snap_elements": 2,
            # gui_bench_300_scroll_rebuilds intentionally missing
            "counter_cold_start_ms": 10.0,
        }
        ok, rows, errors = check_budgets.compare_budgets(SYNTHETIC_BUDGETS, "linux-x86_64", measured)
        self.assertFalse(ok)
        self.assertTrue(any("gui_bench_300_scroll_rebuilds" in e for e in errors), errors)
        status = {r["metric"]: r["status"] for r in rows}
        self.assertEqual(status["gui_bench_300_scroll_rebuilds"], "MISSING")

    def test_fail_on_unknown_platform(self):
        ok, rows, errors = check_budgets.compare_budgets(SYNTHETIC_BUDGETS, "plan9-mips", {})
        self.assertFalse(ok)
        self.assertEqual(rows, [])
        self.assertTrue(any("unknown platform" in e for e in errors), errors)

    def test_update_baselines_recomputes_limits(self):
        doc = copy.deepcopy(SYNTHETIC_BUDGETS)
        check_budgets.update_baselines(
            doc,
            "linux-x86_64",
            {
                "counter_binary_bytes": 2000,
                "counter_snap_elements": 4,
                "gui_bench_300_scroll_rebuilds": 0,
                "counter_cold_start_ms": 12.5,
            },
            commit="abc1234",
            measured_runs=5,
        )
        plat = doc["platforms"]["linux-x86_64"]
        self.assertEqual(plat["baseline_commit"], "abc1234")
        self.assertEqual(plat["measured_runs"], 5)
        by_name = {e["metric"]: e for e in plat["metrics"]}
        self.assertEqual(by_name["counter_binary_bytes"]["limit"], 2100)
        self.assertEqual(by_name["counter_snap_elements"]["limit"], 4)
        self.assertEqual(by_name["gui_bench_300_scroll_rebuilds"]["limit"], 1)
        self.assertEqual(by_name["counter_cold_start_ms"]["limit"], 37.5)


class DeliberateSlowdownTests(unittest.TestCase):
    def test_rebuild_on_scroll_slowdown_fails_gate(self):
        """Injecting -define:DAGDA_PERF_TEST_SLOWDOWN=true forces a full rebuild
        on every wheel event and must make perf/check_budgets.py fail."""
        with tempfile.TemporaryDirectory(prefix="dagda-perf-slowdown-") as td:
            tmp = Path(td)
            slow_bin = check_budgets.build_binary(
                "benchmarks/gui-bench",
                tmp / "gui-bench-slow",
                extra_flags=["-define:DAGDA_PERF_TEST_SLOWDOWN=true"],
            )
            client_bin = check_budgets.ensure_client(ROOT / "build" / "dagda-client")
            out_json = tmp / "slowdown-result.json"

            res = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "perf" / "check_budgets.py"),
                    "--platform",
                    "linux-x86_64",
                    "--only",
                    "gui_bench_300_scroll_rebuilds",
                    "--gui-bench-bin",
                    str(slow_bin),
                    "--client-bin",
                    str(client_bin),
                    "--out-json",
                    str(out_json),
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertNotEqual(
                res.returncode,
                0,
                f"expected gate to fail under deliberate slowdown; stdout:\n{res.stdout}\nstderr:\n{res.stderr}",
            )
            self.assertTrue(out_json.is_file(), res.stdout)
            payload = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertFalse(payload["ok"])
            rows = {r["metric"]: r for r in payload["rows"]}
            self.assertIn("gui_bench_300_scroll_rebuilds", rows)
            row = rows["gui_bench_300_scroll_rebuilds"]
            self.assertEqual(row["status"], "FAIL", row)
            self.assertGreaterEqual(
                row["measured"],
                check_budgets.SCROLL_BURST_EVENTS,
                f"expected >= {check_budgets.SCROLL_BURST_EVENTS} rebuilds under slowdown, got {row}",
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
