"""verify, judge and step decide from a results file and the install's readings beside it."""

import unittest
from typing import Any

from loadtest import judge


def results(missing: int = 0, refused: int = 0, kept: bool | None = True, passed: bool = True, redis: float = 95.0) -> dict[str, Any]:
    return {
        "write": {"runs_sent": 100, "run_errors": refused, "first_error": None},
        "errors": {"upload": 0},
        "stored": {"missing_runs": missing, "runs_stored": 100 - missing, "runs_sent": 100, "error": None},
        "lag": {"never_readable": 0, "p95_seconds": 2.0},
        "cluster": {"kept_up": {"ingestion_queue": kept}},
        "targets": {
            "stored_within_seconds_p99": {"observed": "lag_p99", "observed_seconds": 3.0, "target_seconds": 60, "passed": True},
            "trace_load_seconds_p99": {"observed": "read_trace_p99", "observed_seconds": None, "target_seconds": 5, "passed": None},
            "no_missing_runs": {"missing": missing, "passed": missing == 0},
        },
        "metrics": {"redis-memory": {"peak": redis, "end": 60.0, "unit": "% of maxmemory", "samples": 5}},
        "passed": passed,
    }


def sample(pending: float, rows: float | None) -> dict[str, Any]:
    smithdb = {"query_admission_queue_length": 0.0, **({} if rows is None else {"ingest_flush_rows_sum{status=success,level=L0}": rows})}
    return {"queues": {"ingestion_queue.pending": pending}, "smithdb": smithdb, "replicas": {"smithdb": 1}, "unread": []}


class VerifyTest(unittest.TestCase):
    def run_verify(self, r: dict[str, Any]) -> int:
        import json
        import tempfile
        from pathlib import Path
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "verify.json")

            def run_load(args: list[str]) -> int:
                out.write_text(json.dumps(r))
                return 1

            with mock.patch.object(judge, "run_load", run_load), mock.patch.object(judge, "show_logs", lambda *a: None):
                return judge.verify_main(["--namespace", "ls", "--results", str(out)])

    def test_an_unread_stored_count_is_not_end_to_end(self) -> None:
        # The stored count failed for the whole settle: no hop failed, but nothing confirmed a run readable.
        unread = results()
        unread["stored"] = {"missing_runs": None, "runs_stored": None, "runs_sent": 100, "error": "HTTPError: 500"}
        self.assertEqual(self.run_verify(unread), 1)

    def test_every_run_read_back_is_end_to_end(self) -> None:
        self.assertEqual(self.run_verify(results()), 0)


class HopsTest(unittest.TestCase):
    def verdicts(self, r: dict[str, Any], series: list[dict[str, Any]]) -> dict[str, bool | None]:
        return {hop: ok for hop, _, ok, _ in judge.hops(r, series)}

    def test_every_hop_passes_when_runs_flow(self) -> None:
        self.assertEqual(set(self.verdicts(results(), [sample(0, 10), sample(0, 110)]).values()), {True})

    def test_runs_left_in_redis_stop_at_drained(self) -> None:
        v = self.verdicts(results(missing=40), [sample(0, 10), sample(40, 70)])
        self.assertEqual((v["accepted"], v["drained"], v["flushed"], v["readable"]), (True, False, True, False))

    def test_an_unread_install_is_not_read_never_ok(self) -> None:
        v = self.verdicts(results(), [])
        self.assertEqual((v["drained"], v["flushed"]), (None, None))

    def test_rows_flushed_before_the_first_flush_series_count_from_zero(self) -> None:
        v = self.verdicts(results(), [sample(0, None), sample(0, 100)])
        self.assertTrue(v["flushed"])

    def test_an_unread_smithdb_is_not_zero_rows(self) -> None:
        unread = {**sample(0, None), "unread": ["smithdb metrics from 1 of 1 pods"]}
        self.assertIsNone(self.verdicts(results(), [unread, sample(0, 100)])["flushed"])

    def test_refused_runs_stop_at_accepted(self) -> None:
        self.assertFalse(self.verdicts(results(refused=3), [sample(0, 1), sample(0, 2)])["accepted"])


class HeldTest(unittest.TestCase):
    def test_a_climbing_backlog_did_not_hold_even_with_every_target_met(self) -> None:
        self.assertFalse(judge.held(results(kept=False, redis=50)))
        self.assertTrue(judge.held(results(kept=None, redis=50)))
        self.assertFalse(judge.held(results(passed=False, redis=50)))

    def test_redis_past_80_percent_did_not_hold(self) -> None:
        self.assertEqual(judge.failures(results(redis=79.9)), [])
        self.assertIn("Redis reached 80%", judge.failures(results(redis=80.0))[0])

    def test_a_load_stopped_at_a_limit_says_why_and_not_that_the_sender_fell_behind(self) -> None:
        # The collector stopped the load at Redis's limit: it sent less than asked, and that is the install's.
        r = results(redis=81.0)
        r["settings"] = {"duration_seconds": 600}
        r["write"] |= {"stopped_early": "Redis reached 81% of its maxmemory (at most 80%)", "target_traces_per_second": 5.0, "steady_traces_per_second": 1.0}
        self.assertEqual(judge.failures(r), ["the load was stopped before its duration: Redis reached 81% of its maxmemory (at most 80%)"])

    def test_a_restart_did_not_hold_and_says_why(self) -> None:
        r = results(redis=50)
        r["metrics"]["oom-killed"] = {"during_run": 0, "restarts_during_run": 1,
                                      "restarted": [{"container": "ingest-queue-0/ingest-queue", "restarts": 1, "reason": "Error", "exit_code": 2}]}
        self.assertEqual(judge.failures(r), ["a container restarted during the run: ingest-queue-0/ingest-queue (Error, exit 2)"])

    def test_a_sender_that_fell_behind_measured_itself_not_the_install(self) -> None:
        r = results(redis=50)
        r["settings"] = {"duration_seconds": 600}
        r["write"] |= {"target_traces_per_second": 50.0, "steady_traces_per_second": 47.6, "dropped_starts": 0, "schedule_lag_seconds": {"p99": 0.2}}
        self.assertTrue(judge.held(r))
        r["write"] |= {"steady_traces_per_second": 40.0, "dropped_starts": 3, "schedule_lag_seconds": {"p99": 4.0}}
        self.assertEqual(len(judge.sender_behind(r)), 3)
        self.assertFalse(judge.held(r))

    def test_a_trace_short_of_a_handful_is_rounding_not_the_sender(self) -> None:
        # A coding agent's step: 5.1 traces due in 1,320 s, 4.4 a second's worth sent.
        r = results(redis=50)
        r["settings"] = {"duration_seconds": 1320}
        r["write"] |= {"target_traces_per_second": 0.0039, "steady_traces_per_second": 0.0033}
        self.assertEqual(judge.sender_behind(r), [])

    def test_without_a_plan_params_levels_judge_and_a_crossing_is_observed_not_failed(self) -> None:
        verdicts = judge.signals(results(), None, [sample(0, 1)])
        redis = next(v for v in verdicts if v["item"] == "watch:redis-memory")
        self.assertEqual(redis["verdict"], "observed")
        self.assertIn("ABOVE the alarm level", redis["detail"])
        self.assertEqual([v["item"] for v in judge.crossed(verdicts)], ["watch:redis-memory"])

    def test_the_watch_list_follows_the_topology_read(self) -> None:
        unified = {i["id"] for i in judge.watch_items(None, "unified")}
        self.assertNotIn("compaction-jobs", unified)
        self.assertIn("compaction-jobs", {i["id"] for i in judge.watch_items(None, "cluster")})


if __name__ == "__main__":
    unittest.main()


class VerifyReadingTest(unittest.TestCase):
    def test_a_task_left_in_the_queue_after_every_run_is_stored_is_not_this_runs(self) -> None:
        # magus, 2026-11-26: 0.18.4's backfill left one task; verify failed a run that lost nothing.
        self.assertEqual(judge._drained(1.0, True)[0], True)
        self.assertEqual(judge._drained(1.0, False), (False, "1 pending"))
        self.assertEqual(judge._drained(None, True), (None, "not read"))

    def test_a_log_is_its_warnings_and_errors_each_once(self) -> None:
        text = "\n".join([
            '[pod/q/ingest-queue] {"level":"INFO","msg":"Persisted batched runs successfully"}',
            '[pod/q/ingest-queue] {"level":"ERROR","msg":"write failed","error":"redis: OOM"}',
            '[pod/q/ingest-queue] {"level":"ERROR","msg":"write failed","error":"redis: OOM"}',
        ])
        self.assertEqual(judge.log_summary(text), ["ERROR  write failed: redis: OOM  (x2)"])
        quiet = judge.log_summary('{"level":"INFO","msg":"backfill complete"}')
        self.assertEqual(quiet, ["no warning or error in its last lines; the latest:", "INFO  backfill complete"])
