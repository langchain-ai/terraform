"""Colour schemes beyond the brand's own dark and light: each a small spec (the ground, text,
an accent, a brand colour for chips, a muted label, a faint rule and the three status colours),
from which every role theme.py draws with is derived.

The specs take their hues from popular editor themes and are numbered, not named. A derived
colour that would be hard to read on its ground (a label, a status) is moved toward the text
colour until it is, so every scheme keeps the brand palette's rule: colour carries meaning,
and meaning stays legible.

No smithtop imports: settings.py lists these names before theme.py exists.
"""

from __future__ import annotations

# id: (name, kind, ground, text, accent, brand, label, faint, ok, warn, fail)
SPECS: dict[str, tuple[str, ...]] = {
    "theme-1": ("Theme 1", "dark", "#282A36", "#F8F8F2", "#BD93F9", "#FF79C6", "#6272A4",
                 "#44475A", "#50FA7B", "#FFB86C", "#FF5555"),
    "theme-2": ("Theme 2", "dark", "#282C34", "#ABB2BF", "#61AFEF", "#C678DD",
                     "#7F848E", "#3E4451", "#98C379", "#E5C07B", "#E06C75"),
    "theme-3": ("Theme 3", "dark", "#272822", "#F8F8F2", "#66D9EF", "#AE81FF", "#90908A", "#49483E",
              "#A6E22E", "#E6DB74", "#F92672"),
    "theme-4": ("Theme 4", "dark", "#002B36", "#93A1A1", "#268BD2", "#6C71C4", "#657B83",
                 "#073642", "#859900", "#B58900", "#DC322F"),
    "theme-5": ("Theme 5", "light", "#FDF6E3", "#586E75", "#268BD2", "#6C71C4", "#657B83", "#EEE8D5",
             "#859900", "#B58900", "#DC322F"),
    "theme-6": ("Theme 6", "dark", "#2E3440", "#D8DEE9", "#88C0D0", "#5E81AC", "#7B88A1", "#3B4252",
              "#A3BE8C", "#EBCB8B", "#BF616A"),
    "theme-7": ("Theme 7", "dark", "#282828", "#EBDBB2", "#83A598", "#458588", "#928374", "#3C3836",
             "#B8BB26", "#FABD2F", "#FB4934"),
    "theme-8": ("Theme 8", "light", "#FBF1C7", "#3C3836", "#076678", "#458588", "#7C6F64",
                  "#EBDBB2", "#79740E", "#B57614", "#9D0006"),
    "theme-9": ("Theme 9", "dark", "#1A1B26", "#C0CAF5", "#7AA2F7", "#BB9AF7", "#565F89",
                  "#292E42", "#9ECE6A", "#E0AF68", "#F7768E"),
    "theme-10": ("Theme 10", "dark", "#1E1E2E", "#CDD6F4", "#89B4FA", "#CBA6F7", "#7F849C", "#313244",
              "#A6E3A1", "#F9E2AF", "#F38BA8"),
    "theme-11": ("Theme 11", "light", "#EFF1F5", "#4C4F69", "#1E66F5", "#8839EF", "#6C6F85",
                 "#CCD0DA", "#40A02B", "#DF8E1D", "#D20F39"),
    "theme-12": ("Theme 12", "dark", "#303446", "#C6D0F5", "#8CAAEE", "#CA9EE6", "#838BA7",
                   "#414559", "#A6D189", "#E5C890", "#E78284"),
    "theme-13": ("Theme 13", "dark", "#0D1117", "#E6EDF3", "#58A6FF", "#1F6FEB",
                      "#8B949E", "#30363D", "#3FB950", "#D29922", "#F85149"),
    "theme-14": ("Theme 14", "light", "#FFFFFF", "#1F2328", "#0969DA", "#0969DA",
                       "#656D76", "#D0D7DE", "#1A7F37", "#9A6700", "#D1242F"),
    "theme-15": ("Theme 15", "dark", "#011627", "#D6DEEB", "#82AAFF", "#C792EA",
                        "#637777", "#1D3B53", "#ADDB67", "#ECC48D", "#EF5350"),
    "theme-16": ("Theme 16", "dark", "#0F111A", "#A6ACCD", "#82AAFF", "#C792EA", "#717CB4",
                 "#1F2233", "#C3E88D", "#FFCB6B", "#F07178"),
    "theme-17": ("Theme 17", "dark", "#0B0E14", "#BFBDB6", "#59C2FF", "#E6B450", "#565B66", "#1E222A",
             "#AAD94C", "#FFB454", "#D95757"),
    "theme-18": ("Theme 18", "light", "#FCFCFC", "#5C6166", "#399EE6", "#FA8D3E", "#8A9199",
                 "#E7EAED", "#86B300", "#F2AE49", "#E65050"),
    "theme-19": ("Theme 19", "dark", "#193549", "#FFFFFF", "#FFC600", "#0088FF", "#8DA8C2",
                    "#1F4662", "#3AD900", "#FF9D00", "#FF628C"),
    "theme-20": ("Theme 20", "dark", "#292D3E", "#A6ACCD", "#82AAFF", "#C792EA", "#676E95", "#34324A",
             "#C3E88D", "#FFCB6B", "#FF5370"),
    "theme-21": ("Theme 21", "dark", "#262335", "#F0EFF6", "#36F9F6", "#FF7EDB", "#848BBD", "#34294F",
               "#72F1B8", "#FEDE5D", "#FE4450"),
    "theme-22": ("Theme 22", "dark", "#2D2B55", "#FFFFFF", "#FAD000", "#B362FF", "#A599E9", "#3B3870",
              "#3AD900", "#FF9D00", "#EC3A37"),
    "theme-23": ("Theme 23", "dark", "#1C1E26", "#D5D8DA", "#25B0BC", "#E95678",
                     "#6C6F93", "#2E303E", "#29D398", "#FAB795", "#E95678"),
    "theme-24": ("Theme 24", "dark", "#2D353B", "#D3C6AA", "#7FBBB3", "#A7C080", "#859289",
                    "#3D484D", "#A7C080", "#DBBC7F", "#E67E80"),
    "theme-25": ("Theme 25", "light", "#FDF6E3", "#5C6A72", "#3A94C5", "#8DA101", "#939F91",
               "#EFEBD4", "#8DA101", "#DFA000", "#F85552"),
    "theme-26": ("Theme 26", "dark", "#191724", "#E0DEF4", "#EBBCBA", "#C4A7E7", "#6E6A86",
                 "#26233A", "#9CCFD8", "#F6C177", "#EB6F92"),
    "theme-27": ("Theme 27", "light", "#FAF4ED", "#575279", "#D7827E", "#907AA9", "#797593", "#F2E9E1",
              "#56949F", "#EA9D34", "#B4637A"),
    "theme-28": ("Theme 28", "dark", "#1F1F28", "#DCD7BA", "#7E9CD8", "#957FB8", "#727169",
                  "#2A2A37", "#98BB6C", "#E6C384", "#FF5D62"),
    "theme-29": ("Theme 29", "dark", "#2D2A2E", "#FCFCFA", "#78DCE8", "#AB9DF2", "#727072",
                 "#403E41", "#A9DC76", "#FFD866", "#FF6188"),
    "theme-30": ("Theme 30", "light", "#FAFAFA", "#383A42", "#4078F2", "#A626A4", "#A0A1A7",
                 "#E5E5E6", "#50A14F", "#C18401", "#E45649"),
}

# The least contrast with the ground each role keeps (WCAG ratios): body text, then the labels
# and status colours that carry meaning, then accents used for titles and charts.
TEXT_MIN, MEANING_MIN, ACCENT_MIN = 4.5, 3.0, 2.5


def _rgb(hex_colour: str) -> tuple[float, float, float]:
    h = hex_colour.lstrip("#")
    return tuple(int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))  # type: ignore[return-value]


def _hex(rgb: tuple[float, float, float]) -> str:
    return "#" + "".join(f"{round(max(0.0, min(1.0, c)) * 255):02X}" for c in rgb)


def luminance(hex_colour: str) -> float:
    def lin(c: float) -> float:
        return c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (lin(c) for c in _rgb(hex_colour))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def contrast(a: str, b: str) -> float:
    la, lb = sorted((luminance(a), luminance(b)), reverse=True)
    return (la + 0.05) / (lb + 0.05)


def mix(a: str, b: str, t: float) -> str:
    """a moved t of the way to b."""
    return _hex(tuple(x + (y - x) * t for x, y in zip(_rgb(a), _rgb(b), strict=True)))


def legible(colour: str, ground: str, toward: str, least: float) -> str:
    """colour, moved toward `toward` in small steps until it has least contrast with ground."""
    t = 0.0
    while contrast(colour if t == 0 else mix(colour, toward, t), ground) < least and t < 1:
        t = round(t + 0.05, 2)
    return colour if t == 0 else mix(colour, toward, t)


def palette(spec: tuple[str, ...]) -> dict[str, str]:
    """Every role theme.py draws with, from a spec."""
    _, kind, ground, text, accent, brand, label, faint, ok, warn, fail = spec
    # The opposite pole: where a colour goes to be read on this ground.
    pole = "#FFFFFF" if kind == "dark" else "#000000"
    text = legible(text, ground, pole, TEXT_MIN)
    accent = legible(accent, ground, text, ACCENT_MIN)
    on_chip = max((ground, text, "#FFFFFF", "#000000"), key=lambda c: contrast(c, brand))
    return {
        "ACCENT": accent, "BRAND": brand, "TEXT": text,
        # text on an accent chip
        "INK": max((ground, text, "#FFFFFF", "#000000"), key=lambda c: contrast(c, accent)),
        "ON_CHIP": on_chip,
        "LABEL": legible(label, ground, text, MEANING_MIN),
        "FAINT": faint,
        "OK": legible(ok, ground, text, MEANING_MIN),
        "WARN": legible(warn, ground, text, MEANING_MIN),
        "FAIL": legible(fail, ground, text, MEANING_MIN),
        "FAIL_EDGE": legible(fail, ground, text, ACCENT_MIN),
        "CHART_MEM": mix(accent, text, 0.35),
        "CHART_NET": mix(accent, text, 0.65),
        "MARK_ROLLOUT": mix(text, ground, 0.3),
        "GROUND": ground,
    }


PALETTES = {sid: palette(spec) for sid, spec in SPECS.items()}
NAMES = {sid: spec[0] for sid, spec in SPECS.items()}
KINDS = {sid: spec[1] for sid, spec in SPECS.items()}
