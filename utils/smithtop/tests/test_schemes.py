import re

import pytest
from rich.console import Console

from smithtop import preview, schemes, settings, theme


def test_thirty_schemes_each_with_every_role_the_brand_palettes_have():
    assert len(schemes.SPECS) == 30
    for sid, p in schemes.PALETTES.items():
        assert p.keys() == theme.PALETTES["dark"].keys(), sid
        assert all(re.fullmatch(r"#[0-9A-F]{6}", v) for v in p.values()), sid
    assert set(settings.THEME.choices) == {"auto", *theme.PALETTES}


def test_schemes_are_numbered():
    assert list(schemes.SPECS) == [f"theme-{i}" for i in range(1, 31)]
    assert [schemes.NAMES[s] for s in schemes.SPECS] == [f"Theme {i}" for i in range(1, 31)]


@pytest.mark.parametrize("sid", list(schemes.SPECS))
def test_every_scheme_keeps_text_labels_and_states_legible_on_its_ground(sid):
    p, contrast = schemes.PALETTES[sid], schemes.contrast
    assert contrast(p["TEXT"], p["GROUND"]) >= schemes.TEXT_MIN
    for role in ("LABEL", "OK", "WARN", "FAIL"):
        assert contrast(p[role], p["GROUND"]) >= schemes.MEANING_MIN, role
    assert contrast(p["ON_CHIP"], p["BRAND"]) >= 3 and contrast(p["INK"], p["ACCENT"]) >= 3


def test_the_preview_draws_with_the_scheme_it_is_given_not_the_chosen_one():
    p = schemes.PALETTES["theme-8"]
    console = Console(width=80, height=26, force_terminal=True, color_system="truecolor",
                      record=True)
    console.print(preview.mini_dashboard(p, "Theme 8"), height=26)
    html = console.export_html(inline_styles=True).lower()
    for role in ("GROUND", "ACCENT", "OK", "WARN", "FAIL", "CHART_MEM", "CHART_NET", "BRAND"):
        assert p[role].lower() in html, role
    assert theme.PALETTES["dark"]["GROUND"].lower() not in html
