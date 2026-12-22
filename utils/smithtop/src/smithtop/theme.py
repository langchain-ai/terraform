"""Every colour and glyph smithtop draws with, in one place.

Colour carries meaning here, and only here. The tokens are LangChain's brand
tokens (content-studio workspace/assets/brand/langchain-tokens.json): one
accent for chrome, muted blues for labels, and the status colours only for a
real state. An audit of the first design found three different hues all
styling chrome, seven near-identical greys, and yellow meaning both "focus" and
"warning", so a failing cluster looked like a healthy one with a different
tab colour. A state also carries a glyph, so it never rides on colour alone.
"""

from __future__ import annotations

# Chrome
ACCENT = "#7FC8FF"   # section titles, column headers, the active tab, "in progress"
BRAND = "#006DDD"    # the mark, and chips that say what is selected or focused
TEXT = "#E5F4FF"     # emphasised values
INK = "#030710"      # dark text on a light chip
LABEL = "#40668D"    # labels, key hints, anything secondary
FAINT = "#2F4B68"    # rules, dividers, placeholders

# State
OK = "#8CDB9B"
WARN = "#FBB0A5"
FAIL = "#DB8C8C"
FAIL_EDGE = "#8C3D3D"  # the brand's fail border: a failing card's frame

BOLD_OK, BOLD_WARN, BOLD_FAIL = f"bold {OK}", f"bold {WARN}", f"bold {FAIL}"
HEAD = f"bold {ACCENT}"                   # a heading
KEY = f"bold {TEXT}"                      # a key name in a hint
CHIP = f"bold #F2FAFF on {BRAND}"         # the name chip, a selection, the section with the keys
TAB_ON = f"bold {INK} on {ACCENT}"        # the active tab, and a value awaiting Enter
CHIP_WARN = f"bold {INK} on {WARN}"       # a paused refresh: a state worth seeing

# Charts: cpu and memory are two blues, the request mark is the accent, the limit is quiet.
CHART_CPU, CHART_MEM, CHART_NET = ACCENT, "#99D3FF", "#B2DEFF"
MARK_REQUEST, MARK_LIMIT = ACCENT, LABEL
MARK_ROLLOUT, MARK_SCALE = "#CCE9FF", BRAND   # ┊ where a rollout began / an autoscaler acted

# A state's glyph, so colour is never the only signal.
G_OK, G_WARN, G_FAIL, G_PENDING = "●", "▲", "✖", "◐"
G_NODATA = "?"  # a rule smithtop could not read: neither healthy nor failing, so it gets no state glyph

LEVEL_GLYPH = {"ok": G_OK, "warn": G_WARN, "fail": G_FAIL, "idle": G_PENDING}
LEVEL_STYLE = {"ok": OK, "warn": BOLD_WARN, "fail": BOLD_FAIL, "info": ACCENT, "idle": LABEL}

# A panel's status (PanelResult.status).
STATUS_STYLE = {
    "ok": OK,
    "no access": BOLD_WARN,
    "unavailable": LABEL,
    "not configured": LABEL,
    "error": BOLD_FAIL,
}

# The LangSmith CLI's pixel mark (langchainplus sdks/go/cli/internal/cmd/login_success.go,
# which prints it in bright blue). One colour: the brand never recolours its parts.
MARK = (
    "▄█▄               ",
    "████▄             ",
    "██████▄ ▄▄▄▄▄▄    ",
    " ██████ ██████▀   ",
    "  ▀████  ▀██▀     ",
    "    ▀█ ▄███▄▄     ",
    "██████▀███████▄   ",
    " █████  ▀███████▄ ",
    "  ▀▀█▀    ▀▀███▀▀ ",
)
MARK_WIDTH = len(MARK[0])
