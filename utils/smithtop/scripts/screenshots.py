"""The README's screenshots, drawn from the made-up clusters of `smithtop fleet --test`.

Run by `make screenshots`, once per palette (SMITHTOP_THEME picks it before the
theme is imported). Made-up clusters, not a real one: a screenshot of a live
install shows node names and addresses, which never go in this repository.

    SMITHTOP_THEME=dark  uv run python scripts/screenshots.py docs/screenshots
    SMITHTOP_THEME=light uv run python scripts/screenshots.py docs/screenshots
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path

from rich.console import Console
from rich.terminal_theme import DEFAULT_TERMINAL_THEME, TerminalTheme

from smithtop import demo, theme
from smithtop.dashboard import render_screen, splash
from smithtop.fleet import FleetPage
from smithtop.panel import run_panels

# The page behind the drawing: the brand's grounds, so the palette is seen as it is meant to be.
GROUND = {"dark": ((3, 7, 16), (229, 244, 255)), "light": ((242, 250, 255), (13, 19, 34))}
WIDTH, HEIGHT = 150, 44


def main(out: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    background, foreground = GROUND[theme.MODE]
    colours = DEFAULT_TERMINAL_THEME.ansi_colors._colors
    page = TerminalTheme(background, foreground, [tuple(c) for c in colours[:8]],
                         [tuple(c) for c in colours[8:]])
    runtimes = {n: demo.runtime(n) for n in demo.names()}
    for rt in runtimes.values():
        if rt.panels:
            rt.results = run_panels(rt.panels, timeout=10)
    staging, now = runtimes[f"{demo.PREFIX}staging"], time.time()

    def shot(name: str, renderable, width: int = WIDTH, height: int = HEIGHT) -> None:
        console = Console(record=True, width=width, height=height, force_terminal=True,
                          color_system="truecolor", file=open(os.devnull, "w"))
        console.print(renderable, height=height)
        console.save_svg(str(out / f"{name}-{theme.MODE}.svg"), title="smithtop", theme=page)

    shot("glance", render_screen(staging.cfg, staging.panels, staging.results, staging.adapter,
                                 now, tab=0, view=staging.view))
    shot("core", render_screen(staging.cfg, staging.panels, staging.results, staging.adapter,
                               now, tab=2, view=staging.view))
    if theme.MODE == "dark":  # one of each is enough for the pages that aren't Glance
        shot("fleet", FleetPage(list(runtimes.values()), 0, 5.0, 0, now))
        shot("splash", splash(staging), width=100, height=24)


if __name__ == "__main__":
    main(Path(sys.argv[1] if len(sys.argv) > 1 else "docs/screenshots"))
