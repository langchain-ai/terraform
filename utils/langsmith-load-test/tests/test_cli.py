import unittest

from profiles import document as profile

from loadtest.cli import build_parser, cluster_options, cluster_rows, machine_lines, resolve
from loadtest.profile import from_document
from loadtest.results import ERROR_CHARS, short_error
from loadtest.runner import LoadSettings


def parse(*argv: str) -> dict:
    parsed = vars(build_parser(LoadSettings()).parse_args(argv))
    cluster_options(parsed)
    return parsed


def arguments(*argv: str) -> dict:
    values = parse(*argv)
    for name in ("json", "results", "profile"):
        values.pop(name)
    return values


class ResolveTest(unittest.TestCase):
    def test_no_rate_is_the_closed_loop_default(self) -> None:
        loaded, values = resolve(arguments(), None)
        settings = LoadSettings(**values)
        # Hand-written: 10 closed-loop users for 10 s, no reads, and the model's 10 runs a trace.
        self.assertIsNone(values["traces_per_second"])
        self.assertIsNone(values["reads_per_second"])
        self.assertEqual((settings.users, settings.duration_seconds, settings.read), (10, 10.0, False))
        self.assertEqual((loaded.runs_per_trace, loaded.feedback_per_trace), (10.0, 0.5))

    def test_profile_sets_the_rate_and_peak_the_peak(self) -> None:
        loaded = from_document(profile())
        _, values = resolve(arguments(), loaded)
        self.assertEqual(values["traces_per_second"], 50.0)
        _, values = resolve(arguments("--peak"), loaded)
        self.assertEqual(values["traces_per_second"], 150.0)
        _, values = resolve(arguments("--traces-per-second", "7"), loaded)
        self.assertEqual(values["traces_per_second"], 7.0)

    def test_profile_read_rate_applies_when_reads_are_enabled(self) -> None:
        _, values = resolve(arguments("--read"), from_document(profile()))
        self.assertEqual(LoadSettings(**values).reads_per_second, 20.0)

    def test_a_few_traces_are_each_followed_for_their_lag(self) -> None:
        # A coding agent's step starts 15 traces: 5% of them is none, so the share rises to follow every one.
        _, few = resolve(arguments("--traces-per-second", "0.04", "--duration-seconds", "300", "--ramp-up-seconds", "120"), None)
        self.assertEqual(few["lag_sample"], 1.0)
        _, many = resolve(arguments("--traces-per-second", "50", "--duration-seconds", "600"), None)
        self.assertEqual(many["lag_sample"], 0.05)

    def test_contradictions_are_refused(self) -> None:
        with self.assertRaises(ValueError):
            resolve(arguments("--users", "5", "--traces-per-second", "2"), None)
        with self.assertRaises(ValueError):
            resolve(arguments("--peak"), None)
        with self.assertRaises(ValueError):
            _, values = resolve(arguments("--read"), None)
            LoadSettings(**values)

    def test_feedback_override_replaces_the_profile_value(self) -> None:
        loaded, _ = resolve(arguments("--feedback-per-trace", "2"), from_document(profile()))
        self.assertEqual(loaded.feedback_per_trace, 2.0)


if __name__ == "__main__":
    unittest.main()


class ProjectsTest(unittest.TestCase):
    def test_one_project_keeps_its_name_and_many_are_numbered_busiest_first(self) -> None:
        from types import SimpleNamespace
        from uuid import uuid4

        from loadtest import cli
        from loadtest.traffic import Traffic

        made: list[str] = []

        def create_project(project_name: str, upsert: bool) -> SimpleNamespace:
            made.append(project_name)
            return SimpleNamespace(id=uuid4())

        client = SimpleNamespace(create_project=create_project)
        self.assertEqual(cli._projects(client, "load-test", Traffic("t", None)).names, ("load-test",))  # type: ignore[arg-type]
        many = cli._projects(client, "load-test", Traffic("t", None, projects=3, project_skew=0.5))  # type: ignore[arg-type]
        self.assertEqual((many.names, many.skew), (("load-test-000", "load-test-001", "load-test-002"), 0.5))
        self.assertEqual(made, ["load-test", "load-test-000", "load-test-001", "load-test-002"])

    def test_traffic_is_a_name_or_a_file_and_replaces_the_profiles(self) -> None:
        import tempfile
        from pathlib import Path

        self.assertEqual(resolve(arguments(), None)[0].traffic.name, "application")  # what customers send, by default
        coding, values = resolve(arguments("--traffic", "coding"), None)
        self.assertNotIn("traffic", values)
        self.assertEqual((coding.traffic.name, coding.traffic.projects, coding.traffic.metadata_keys), ("coding", 20, 23))
        with tempfile.TemporaryDirectory() as tmp:
            own = Path(tmp, "mine.yaml")
            own.write_text("tree: null\nprojects: 3\nmetadata_keys: 5\n")
            mine, _ = resolve(arguments("--traffic", str(own)), None)
            self.assertEqual((mine.traffic.name, mine.traffic.tree, mine.traffic.projects), ("mine", None, 3))
            own.write_text("tree: null\nproject: 3\n")
            with self.assertRaisesRegex(ValueError, "unknown keys project"):
                resolve(arguments("--traffic", str(own)), None)
        with self.assertRaisesRegex(ValueError, "neither"):
            resolve(arguments("--traffic", "agent"), None)


class ClusterRowsTest(unittest.TestCase):
    def test_a_workload_with_memory_and_no_cpu_reads_not_read(self) -> None:
        # magus, 2026-11-25: a verify's 60 s window gave one workload a memory peak and no CPU rate,
        # and formatting the None stopped the summary with a TypeError.
        rows = cluster_rows({"queue": {"cores_used": None, "memory_peak_mib": 412.4},
                             "backend": {"cores_used": 0.5, "runs_per_core": 20.0}})
        self.assertEqual(rows, [("queue", "not read", "", "412 MiB"), ("backend", "0.50", "20.0", "not read")])


class ShortErrorTest(unittest.TestCase):
    def test_a_batch_error_keeps_its_cause_and_says_how_much_was_cut(self) -> None:
        cause = "Server error (500) caused failure to POST /runs/multipart"
        text = cause + "; trace=x,id=y" * 1000
        short = short_error(text)
        self.assertTrue(short.startswith(cause))
        self.assertTrue(short.endswith(f"({len(text) - ERROR_CHARS:,} more characters)"))
        self.assertEqual(short_error(cause), cause)


class MachineLinesTest(unittest.TestCase):
    def test_the_pods_and_each_disk_read_as_sentences(self) -> None:
        lines = machine_lines({"pods_cores": 2.5, "pods_throttled_share": 0.1, "pods_memory_peak_mib": 3072.0,
                               "disks": {"nvme0n1": {"read_mib_per_second": 0.0, "written_mib_per_second": 4.0, "busy_share": None}}})
        self.assertEqual(lines, ["Every pod together: 2.50 cores, CPU throttled in 10% of periods, memory peak 3.0 GiB.",
                                 "Disk nvme0n1: 4.0 MiB/s written, 0.0 MiB/s read."])
        self.assertEqual(machine_lines(None), [])
