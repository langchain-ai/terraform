"""An experiment's page: each group's highest step held, its long hold, and the first step that did not hold."""

import unittest
from pathlib import Path
from typing import Any

from loadtest import report


def run(group: str, step: str, rate: float, minutes: float, held: bool = True) -> report.Run:
    results: dict[str, Any] = {
        "started_at": "2026-12-01T00:00:00+00:00", "server": {"app_version": "0.18.1"},
        "write": {"runs_sent": 100, "traces_sent": 10, "steady_traces_per_second": rate / 10},
        "stored": {"runs_stored": 100}, "lag": {}, "cluster": {"runs_per_second_sent": rate, "kept_up": {"ingestion_queue": True}},
        "metrics": {}, "passed": held,
    }
    r = report.Run(f"{group}/{step}", Path("exp", group, step), results, [{"t": 0, "redis": {}, "smithdb": {}}])
    r.stats = {"minutes": minutes, "started_at": results["started_at"], "app_version": "0.18.1"}
    return r


class SummaryTest(unittest.TestCase):
    def test_a_ladder_its_hold_and_the_step_that_failed(self) -> None:
        runs = [run("l", "1-1x", 100, 12), run("l", "2-2x", 200, 12), run("l", "3-3x", 300, 12, held=False), run("l", "4-2x", 200, 122)]
        (row,) = report.summary(runs, report.designs(["l=100"]))
        self.assertEqual(row[0:2], ("l", "100 runs/s"))
        self.assertEqual(row[2], "200 runs/s, 20 traces/s, 2 times the design rate")
        self.assertEqual(row[3], "200 runs/s for 122 min: held")
        self.assertTrue(row[4].startswith("300 runs/s: a target failed"))

    def test_every_step_held_and_no_hold_says_so(self) -> None:
        (row,) = report.summary([run("s", "1-1x", 10, 12)], report.designs(["10"]))
        self.assertEqual((row[1], row[3], row[4]), ("10 runs/s", "none run", "none: every step held"))

    def test_the_stamp_names_the_window_and_the_builds(self) -> None:
        lines = report.stamp([run("s", "1-1x", 10, 12)], ["commit abc"])
        self.assertEqual(lines, ["commit abc", "Runs from 2026-12-01 00:00 UTC, 1 of them; LangSmith 0.18.1"])
