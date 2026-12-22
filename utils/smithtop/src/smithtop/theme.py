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

from .appearance import mode

# Two palettes from the same tokens. On a light background the light accent
# (#7FC8FF) and the soft status colours wash out, so light mode takes the deep
# half of each brand pair: the brand blue for the accent, the status borders
# (#3D8C5C, #8C3D3D) for ok and fail, and the extended palette's deep peach for warn.
PALETTES = {
    "dark": {"ACCENT": "#7FC8FF", "BRAND": "#006DDD", "TEXT": "#E5F4FF", "INK": "#030710",
             "ON_CHIP": "#F2FAFF", "LABEL": "#40668D", "FAINT": "#2F4B68",
             "OK": "#8CDB9B", "WARN": "#FBB0A5", "FAIL": "#DB8C8C", "FAIL_EDGE": "#8C3D3D",
             "CHART_MEM": "#99D3FF", "CHART_NET": "#B2DEFF", "MARK_ROLLOUT": "#CCE9FF"},
    "light": {"ACCENT": "#006DDD", "BRAND": "#006DDD", "TEXT": "#0D1322", "INK": "#F2FAFF",
              "ON_CHIP": "#F2FAFF", "LABEL": "#40668D", "FAINT": "#B2DEFF",
              "OK": "#3D8C5C", "WARN": "#B27D75", "FAIL": "#8C3D3D", "FAIL_EDGE": "#8C3D3D",
              "CHART_MEM": "#5BADDF", "CHART_NET": "#1A5EAA", "MARK_ROLLOUT": "#2F4B68"},
}
MODE = mode()  # decided once, before anything draws (see appearance.py)
_P = PALETTES[MODE]

# Chrome
ACCENT = _P["ACCENT"]  # section titles, column headers, the active tab, "in progress"
BRAND = _P["BRAND"]    # the mark, and chips that say what is selected or focused
TEXT = _P["TEXT"]      # emphasised values
INK = _P["INK"]        # text on an accent chip
LABEL = _P["LABEL"]    # labels, key hints, anything secondary
FAINT = _P["FAINT"]    # rules, dividers, placeholders

# State
OK = _P["OK"]
WARN = _P["WARN"]
FAIL = _P["FAIL"]
FAIL_EDGE = _P["FAIL_EDGE"]  # the brand's fail border: a failing card's frame

BOLD_OK, BOLD_WARN, BOLD_FAIL = f"bold {OK}", f"bold {WARN}", f"bold {FAIL}"
HEAD = f"bold {ACCENT}"                   # a heading
KEY = f"bold {TEXT}"                      # a key name in a hint
CHIP = f"bold {_P['ON_CHIP']} on {BRAND}"         # the name chip, a selection, the section with the keys
TAB_ON = f"bold {INK} on {ACCENT}"        # the active tab, and a value awaiting Enter
CHIP_WARN = f"bold {INK} on {WARN}"       # a paused refresh: a state worth seeing

# Charts: cpu and memory are two blues, the request mark is the accent, the limit is quiet.
CHART_CPU, CHART_MEM, CHART_NET = ACCENT, _P["CHART_MEM"], _P["CHART_NET"]
MARK_REQUEST, MARK_LIMIT = ACCENT, LABEL
MARK_ROLLOUT, MARK_SCALE = _P["MARK_ROLLOUT"], BRAND   # ┊ where a rollout began / an autoscaler acted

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
