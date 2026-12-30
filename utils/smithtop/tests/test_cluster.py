from rich.console import Console
from rich.text import Text

from smithtop.cluster import ClusterPage, Section, sections, signal_lines
from smithtop.dashboard import GLANCE_KEYS
from smithtop.langsmith import ProjectsPanel, WorkspacePanel
from smithtop.panel import PanelResult
from smithtop.theme import FAIL_EDGE, WARN


def lines(n, name="x"):
    return Text("\n".join(f"{name} line {i}" for i in range(n)))


def screen(secs, width, height):
    c = Console(record=True, width=width, height=height, color_system=None)
    c.print(ClusterPage(secs), end="")
    return c.export_text().splitlines()


def test_sections_are_boxes_sized_to_their_content_and_packed_into_columns():
    secs = [Section("ALPHA", lines(10, "a")), Section("BETA", lines(2, "b")),
            Section("GAMMA", lines(3, "c"))]
    rows = screen(secs, 140, 20)
    assert len(rows) == 20 and all(len(r) <= 140 for r in rows)
    assert "ALPHA" in rows[0] and "BETA" in rows[0]   # two columns, shortest gets the next
    beta_col = rows[0].index("BETA") - 3              # the box's corner
    gamma = next(i for i, r in enumerate(rows) if "GAMMA" in r)
    assert gamma == 4 and rows[gamma].index("GAMMA") - 3 == beta_col  # right under Beta
    assert "a line 9" in "\n".join(rows) and rows[0].lstrip().startswith("╭")


def test_a_column_too_tall_cuts_its_biggest_section():
    rows = screen([Section("ALPHA", lines(40, "a")), Section("BETA", lines(3, "b"))], 80, 12)
    out = "\n".join(rows)
    assert "BETA" in out and "b line 2" in out  # the small section is whole
    assert "more lines" in out and len(rows) == 12


def test_a_box_border_says_the_sections_state():
    from rich.segment import Segment
    for lvl, want in (("fail", FAIL_EDGE), ("warn", WARN)):
        c = Console(width=40, height=4, color_system="truecolor")
        segs = list(c.render(ClusterPage([Section("A", lines(1), lvl)]), c.options))
        corner = next(s for s in segs if isinstance(s, Segment) and "╭" in s.text)
        assert corner.style.color.triplet.hex.lower() == want.lower()


def test_failed_and_loading_sections_say_so():
    from smithtop.cluster import _extra
    from smithtop.panel import Panel

    class Stub(Panel):
        key, title = "k8s_pods", "Pods"

        def fetch(self):
            return None

        def render(self, data):
            return ""

    assert _extra(Stub(), PanelResult("no access", message="403")).plain == "no access"
    assert _extra(Stub(), None).plain == "loading..."


def test_langsmith_workspace_panels_are_not_on_the_cluster_tab():
    from smithtop import demo
    from smithtop.panel import run_panels
    rt = demo.runtime("test-staging")
    results = run_panels(rt.panels, timeout=10)
    titles = [s.title for s in sections(rt.panels, results, GLANCE_KEYS)]
    for gone in ("PROJECTS (ROOT RUNS IN WINDOW)", "RECENT FEEDBACK", "WORKSPACE OBJECTS",
                 "USAGE LIMITS", "INSTANCE HEALTH"):
        assert gone not in titles
    assert not any(t.startswith("SLOWEST") for t in titles)
    assert titles[0] == "NODES" and titles[-1] == "KUBERNETES SIGNALS"


def test_kubernetes_signals_use_the_catalogs_levels_on_what_is_already_read():
    from smithtop.cloud.base import Autoscaler, PodInfo
    pods = [PodInfo("a-0", "Running", 0, 1, 5, reason="OOMKilled", node="n1"),
            PodInfo("b-0", "Running", 1, 1, 0, node="n1")]
    scalers = [Autoscaler("hpa", "ls", "web", 1, 3, 3, 3)]
    sec = signal_lines({"k8s_pods": PanelResult("ok", {"pods": pods}),
                        "k8s_scaling": PanelResult("ok", {"autoscalers": scalers, "scalings": []})})
    text = sec.body.plain
    assert sec.level == "fail" and "1  OOMKilled" in text
    assert "5  most restarts" in text and "1  autoscalers at their maximum" in text
    assert signal_lines({}) is None


def test_idle_projects_share_a_line_and_workspace_counts_fit_on_one():
    rows = [{"name": "busy", "stats": {"run_count": 5, "error_rate": 0.0}},
            {"name": "quiet-1", "stats": {"run_count": 0}},
            {"name": "quiet-2", "stats": {"run_count": 0}}]
    c = Console(record=True, width=100, color_system=None)
    c.print(ProjectsPanel.render(None, {"rows": rows, "more": False}))
    c.print(WorkspacePanel.render(None, {"tracer_session_count": 11, "dataset_count": 0}))
    out = c.export_text()
    assert "busy" in out and "2 idle: quiet-1, quiet-2" in out
    header = next(line for line in out.splitlines() if "runs" in line)
    assert header.index("runs") < 20  # the table keeps its natural width, not the page's
    assert "11 tracing projects · 0 datasets" in out


def test_workloads_list_problems_and_fold_the_ready_ones():
    from smithtop.cloud.base import WorkloadInfo
    from smithtop.cloud.panels import WorkloadsPanel
    items = [WorkloadInfo("Deployment", "backend", 3, 3, 3, 3),
             WorkloadInfo("Deployment", "queue", 10, 7, 10, 7),
             WorkloadInfo("StatefulSet", "redis", 1, 1, 1, 1)]
    c = Console(record=True, width=100, color_system=None)
    c.print(WorkloadsPanel.render(None, items))
    out = c.export_text()
    assert "queue" in out and "7/10" in out             # short of replicas: its own row
    assert "2 fully ready: backend 3/3, sts/redis" in out


def test_an_optional_panel_the_key_cannot_open_is_quiet_not_a_warning():
    from smithtop.cluster import _extra
    from smithtop.panel import Panel, PanelResult
    from smithtop.theme import LABEL, STATUS_STYLE

    class Stub(Panel):
        def fetch(self):
            return None

        def render(self, data):
            return ""

    class Instance(Stub):
        key, title, optional, needs = "ls_instance", "Instance health", True, "an admin key"

    class Pods(Stub):
        key, title, needs = "k8s_pods", "Pods", "view"

    refused = PanelResult("no access", message="HTTP 403")
    quiet = _extra(Instance(), refused)
    loud = _extra(Pods(), refused)
    assert {span.style for span in quiet.spans} >= {LABEL}
    assert STATUS_STYLE["no access"] in {span.style for span in loud.spans}
