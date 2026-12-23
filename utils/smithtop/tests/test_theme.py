import io
import re
import time
from pathlib import Path

from rich.console import Console

from smithtop import demo, theme
from smithtop.dashboard import Runtime, frame, render_screen, run_dashboard, splash
from smithtop.glance import GlancePage, Sort, look, verdict
from smithtop.panel import PanelResult, run_panels

SRC = Path(__file__).parent.parent / "src" / "smithtop"
def draw(renderable, width, height) -> str:
    c = Console(file=io.StringIO(), width=width, height=height, record=True)
    c.print(renderable, height=height)
    return c.export_text()


def ran(name: str) -> Runtime:
    rt = demo.runtime(name)
    rt.results = run_panels(rt.panels, timeout=10)
    return rt


def screen(rt: Runtime, width: int, height: int, tab: int = 0) -> str:
    return draw(render_screen(rt.cfg, rt.panels, rt.results, rt.adapter, time.time(), tab,
                              view=rt.view), width, height)


STOCK = r"(red|green|yellow|cyan|magenta|blue|white|black|dim|gr[ae]y\d*)"
QUOTED = re.compile(rf"""["'](bold |dim |italic |underline )*{STOCK}( on \w+)?["']""")
MARKUP = re.compile(rf"\[/?(bold |dim )*{STOCK}[] ]")


def test_no_source_file_names_a_stock_colour_but_the_theme():
    bad = [f"{path.relative_to(SRC)}:{n}: {line.strip()}"
           for path in sorted(SRC.rglob("*.py")) if path.name != "theme.py"
           for n, line in enumerate(path.read_text().splitlines(), 1)
           if not line.lstrip().startswith("#") and (QUOTED.search(line) or MARKUP.search(line))]
    assert not bad, "\n".join(bad)


def test_the_tokens_are_the_brand_hexes_and_never_pure_black_or_white():
    hexes = {v for k, v in vars(theme).items() if k.isupper() and isinstance(v, str)
             and re.fullmatch(r"#[0-9A-Fa-f]{6}", v)}
    assert {"#7FC8FF", "#006DDD", "#40668D", "#8CDB9B", "#FBB0A5", "#DB8C8C"} <= hexes
    assert not hexes & {"#000000", "#FFFFFF"}
    assert {len(row) for row in theme.MARK} == {theme.MARK_WIDTH} and len(theme.MARK) == 9


def test_the_verdict_leads_with_the_worst_thing_in_its_own_color():
    results = ran("test-staging").results
    failing = verdict(results, time.time())
    assert failing.plain.startswith("✖ 2 pods failing")
    assert ("LangSmith alert: backlog age", "fail") in look(results, time.time())
    assert failing.spans[0].style == theme.BOLD_FAIL
    warn = verdict({"k8s_events": PanelResult("ok", data=[object(), object()])}, time.time())
    assert warn.plain == "▲ 2 warning events" and warn.spans[0].style == theme.BOLD_WARN
    healthy = verdict({"k8s_pods": PanelResult("ok", data={"pods": []})}, time.time())
    assert healthy.plain == "● all healthy" and healthy.style == theme.OK
    assert "waiting" in verdict({}, time.time()).plain


def test_the_status_heading_carries_the_verdict():
    out = screen(ran("test-staging"), 140, 45)
    assert "STATUS ✖ 2 pods failing" in out


def test_a_small_terminal_says_what_it_hid():
    out = screen(ran("test-staging"), 100, 30)
    note = next(line for line in out.splitlines() if "hidden at this size" in line)
    assert "nodes" in note and "cpu/mem charts" in note
    assert "hidden at this size" not in screen(ran("test-staging"), 200, 60)


def test_the_splash_shows_until_a_panel_answers_and_never_under_once():
    rt = demo.runtime("test-staging")
    shown = draw(frame(rt, None, 0, Sort(), 3600, 10.0, False), 100, 30)
    assert "reading the cluster" in shown and "smithtop" in shown and "test-staging" in shown
    assert "▄█▄" in shown  # the mark
    rt.results = {"k8s_pods": PanelResult("ok", data={"pods": []})}
    assert "reading the cluster" not in draw(frame(rt, None, 0, Sort(), 3600, 10.0, False), 100, 30)
    c = Console(file=io.StringIO(), width=100, height=30, record=True)
    run_dashboard([demo.runtime("test-staging")], once=True, tab=0, console=c)
    assert "reading the cluster" not in c.export_text()
    assert "reading the cluster" in draw(splash(demo.runtime("test-dev")), 100, 30)


def test_the_logo_header_shows_from_120_by_40_and_a_rule_closes_it():
    rt = ran("test-prod-us")
    tall = screen(rt, 120, 40)
    assert "<1-3>" in tall and "▀▀█▀    ▀▀███▀▀" in tall and "context" in tall
    rows = tall.splitlines()
    assert set(rows[9].strip()) == {"─"}  # the mark's 9 rows, a rule, then the tabs
    assert rows[10].lstrip().startswith("1 Glance")
    for w, h in ((119, 40), (120, 39)):
        small = screen(rt, w, h)
        assert "<1-3>" not in small and "▀▀█▀" not in small
        assert small.splitlines()[1].lstrip().startswith("1 G")


def test_the_identity_outlasts_the_adapter_on_a_narrow_header():
    rt = ran("test-staging")
    first = screen(rt, 100, 30).splitlines()[0]
    assert "smithtop" in first and "test-staging" in first and "staging" in first


def test_there_are_three_tabs():
    from smithtop.dashboard import TABS
    assert [t for t, _ in TABS] == ["Glance", "Cluster", "LangSmith"]


def test_every_glance_box_fits_and_names_what_it_hid_at_any_laptop_size():
    rt = ran("test-staging")
    for w, h in ((100, 30), (140, 45), (200, 55)):
        c = Console(width=w, height=h, record=True)
        c.print(GlancePage(rt.results, time.time()), height=h, end="")
        rows = c.export_text().splitlines()
        assert len(rows) <= h and max(len(r) for r in rows) <= w, (w, h)
        assert rows[0].lstrip().startswith("╭")  # every section is a box
    small = screen(rt, 100, 30)
    assert "hidden at this size" in small


def test_a_chosen_palette_paints_its_ground_to_every_cell_of_the_screen(monkeypatch):
    from rich.console import Console
    from rich.text import Text

    monkeypatch.setattr(theme, "PAINT", True)
    console = Console(width=20, height=4, force_terminal=True, color_system="truecolor",
                      file=io.StringIO())
    lines = console.render_lines(theme.grounded(Text("hi", style=f"on {theme.BRAND}")),
                                 console.options.update(height=4), pad=True)
    cells = [seg for line in lines for seg in line if seg.text]
    assert len(lines) == 4
    assert cells[0].style.bgcolor.name == theme.BRAND.lower()  # its own background stays
    assert all(seg.style.bgcolor.name == theme.GROUND.lower() for seg in cells[1:])
    monkeypatch.setattr(theme, "PAINT", False)
    plain = Text("hi")
    assert theme.grounded(plain) is plain  # detected: the terminal's own background
