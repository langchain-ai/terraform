from rich.console import Console
from rich.text import Text

from smithtop.detail import DetailPage
from smithtop.langsmith import ProjectsPanel, WorkspacePanel
from smithtop.panel import Panel, PanelResult


class Lines(Panel):
    def __init__(self, key, title, n):
        self.key, self.title, self.n = key, title, n

    def fetch(self):
        return None

    def render(self, data):
        return Text("\n".join(f"{self.key} line {i}" for i in range(self.n)))


def screen(items, width, height):
    c = Console(record=True, width=width, height=height, color_system=None)
    c.print(DetailPage(items), end="")
    return c.export_text().splitlines()


def test_sections_are_sized_to_their_content_and_packed_into_columns():
    items = [(Lines("a", "Alpha", 10), PanelResult("ok")),
             (Lines("b", "Beta", 2), PanelResult("ok")),
             (Lines("c", "Gamma", 3), PanelResult("ok"))]
    rows = screen(items, 200, 20)
    assert len(rows) == 20 and all(len(r) <= 200 for r in rows)
    assert "ALPHA" in rows[0] and "BETA" in rows[0]   # two columns, shortest gets the next
    beta_col = rows[0].index("BETA")
    gamma = next(i for i, r in enumerate(rows) if "GAMMA" in r)
    assert gamma == 4 and rows[gamma].index("GAMMA") == beta_col  # right under Beta, one gap
    assert "a line 9" in "\n".join(rows)


def test_a_column_too_tall_cuts_its_biggest_section():
    items = [(Lines("a", "Alpha", 40), PanelResult("ok")),
             (Lines("b", "Beta", 3), PanelResult("ok"))]
    rows = screen(items, 80, 12)  # one column
    out = "\n".join(rows)
    assert "BETA" in out and "b line 2" in out  # the small section is whole
    assert "more lines" in out and len(rows) == 12


def test_failed_and_loading_sections_say_so():
    rows = screen([(Lines("a", "Alpha", 1), PanelResult("no access", message="403")),
                   (Lines("b", "Beta", 1), None)], 100, 8)
    out = "\n".join(rows)
    assert "ALPHA  no access" in out and "BETA  loading" in out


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
