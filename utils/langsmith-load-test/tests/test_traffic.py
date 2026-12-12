"""Traffic: three named in params.yaml, anyone's own in a file, and what turns a box's runs a second into
traces a second."""

import tempfile
import unittest
from pathlib import Path

from loadtest import traffic


class TrafficTest(unittest.TestCase):
    def test_the_three_named_traffics_are_what_their_params_say(self) -> None:
        simple, application, coding = (traffic.load(n) for n in traffic.TRAFFIC)
        self.assertIsNone(simple.tree)
        self.assertEqual((simple.projects, simple.metadata_keys), (1, 0))  # verify's quick check, nothing more
        self.assertIsNotNone(application.tree)
        self.assertEqual((application.projects, application.metadata_keys), (20, 23))
        self.assertEqual(coding.record()["name"], "coding")

    def test_runs_a_trace_turn_a_box_rate_into_traces(self) -> None:
        # A coding agent's trace holds about 1,300 runs (its params' measurement), an application's about 10:
        # the same box rate in runs a second is 130 times fewer coding traces.
        coding = traffic.describe(traffic.load("coding"), 10, 0, traces=300)
        application = traffic.describe(traffic.load("application"), 10, 0, traces=2000)
        self.assertTrue(1000 <= coding["runs_per_trace"] <= 1600, coding)
        self.assertTrue(9 <= application["runs_per_trace"] <= 11.5, application)
        self.assertTrue(10 <= coding["kib_per_run"] * 1.024 <= 20, coding)  # about 13 KB a run
        self.assertEqual(traffic.describe(traffic.load("simple"), 10, 98.9), {"runs_per_trace": 10, "kib_per_run": 98.9})

    def test_a_file_describes_anyones_traffic_and_a_wrong_key_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            own = Path(tmp, "team.yaml")
            own.write_text("tree: null\nprojects: 4\nproject_skew: 0\nmetadata_keys: 2\nbatch_runs: 50\n")
            t = traffic.load(str(own))
            self.assertEqual((t.name, t.projects, t.project_skew, t.metadata_keys, t.batch_runs), ("team", 4, 0.0, 2, 50))
            own.write_text("tree: null\nmetadata: 2\n")
            with self.assertRaisesRegex(traffic.TrafficError, "unknown keys metadata"):
                traffic.load(str(own))
            own.write_text("projects: 0\n")
            with self.assertRaisesRegex(traffic.TrafficError, "projects must be"):
                traffic.load(str(own))
        with self.assertRaisesRegex(traffic.TrafficError, "neither"):
            traffic.load("agent")


if __name__ == "__main__":
    unittest.main()
