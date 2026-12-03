"""Lite's figures, for its README, ARCHITECTURE.md and SIZING.md: each drawn as an SVG on a
brand page and shot to PNG by headless Chrome at twice the device scale, in the dark theme. The page, the theme tokens and the shot are the sizing package's (utils/langsmith-sizing,
figures.py), so every figure in this repository shares one palette and one renderer:

    uv run --project ../../utils/langsmith-sizing python diagrams/draw.py --fonts DIR --logos DIR [name ...]

The faces and the logo are read where they are and never copied here; without them a figure is drawn as
a labelled draft and not recorded. Every number on a figure is read from where the docs keep it (SIZING.md's
tables, install/sizes.yaml and install/pins.yaml) and every install step is checked against
box/machine/install.sh, so a figure whose source moved fails here rather than drifting. rendered.json holds the
hash of each page as last drawn.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import re
import tempfile
from collections.abc import Callable, Sequence
from html import escape
from pathlib import Path
from typing import Any

import yaml
from langsmith_sizing.figures import chrome, document, faces, logo, shoot

HERE = Path(__file__).resolve().parent
LITE = HERE.parent
ROOT = LITE.parent.parent
RENDERED = HERE / "rendered.json"
THEMES = ("dark",)  # dark only (Reed, 2026-11-26): one image a figure, the same on every reader's page
W = 1472  # the page's content width: 1600 less the canvas's padding
MONO = 7.9  # Aeonik Mono's advance at 13 px, for sizing chips and placing labels

# Four tenants, told apart by colour and by letter, from the theme's own tokens.
TENANTS = ("var(--accent)", "var(--good)", "var(--text-2)", "var(--warn-line)")

STYLE = """<style>
:root { --lc-grid: 8px; --lc-stroke: calc(var(--lc-grid) / 4); }
svg.fig { display: block; overflow: visible; margin-top: 8px; }
svg.fig text { fill: var(--text); font: 250 15px var(--font-sans); }
svg.fig text.h { font: 600 17px var(--font-sans); }
svg.fig text.hs { font: 600 15px var(--font-sans); }
svg.fig text.hl { font: 250 26px var(--font-sans); letter-spacing: -0.01em; }
svg.fig text.b { fill: var(--muted); }
svg.fig text.m { font: 400 13px var(--font-mono); fill: var(--accent-ink); }
svg.fig text.mm { font: 400 13px var(--font-mono); fill: var(--muted); }
svg.fig text.cap { font: 600 14px var(--font-sans); fill: var(--muted); letter-spacing: 0.01em; }
svg.fig text.gt { fill: var(--warn); }
svg.fig text.on { fill: var(--bg); font: 600 14px var(--font-sans); }
.frame { fill: var(--shell); stroke: var(--frame); }
.card { fill: var(--card); stroke: var(--line); }
.key { fill: var(--hl); stroke: var(--accent); stroke-width: var(--lc-stroke); }
.gap { fill: var(--warn-fill); stroke: var(--warn-line); stroke-width: var(--lc-stroke); stroke-dasharray: 6 5; }
.track { fill: var(--bg); stroke: var(--line); }
.rule { stroke: var(--line); }
.w, .wa, .wr, .wg { fill: none; stroke-width: var(--lc-stroke); stroke-linecap: round; stroke-linejoin: round; }
.w { stroke: var(--connector); }
.wa { stroke: var(--accent); }
.wr { stroke: var(--connector); stroke-dasharray: 7 6; }
.wg { stroke: var(--warn-line); stroke-dasharray: 6 5; }
.mark { stroke: var(--text); stroke-width: var(--lc-stroke); }
.no { stroke: var(--warn-line); stroke-width: var(--lc-stroke); stroke-linecap: round; }
.ball { stroke: var(--bg); stroke-width: var(--lc-stroke); }
.edge { stroke-width: var(--lc-stroke); }
</style>"""

# One arrowhead for every connector, coloured by the line it ends (the brand's connector rules).
DEFS = """<defs><marker id="a" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="4.5" markerHeight="4.5"
markerUnits="strokeWidth" orient="auto-start-reverse"><path d="M0,0.6 L10,5 L0,9.4 z" fill="context-stroke"/></marker></defs>"""


# ---- drawing primitives: each returns SVG markup -------------------------------------------------


def rect(x: float, y: float, w: float, h: float, cls: str = "card", r: float = 10, style: str = "") -> str:
    s = f' style="{style}"' if style else ""
    return f'<rect x="{x:g}" y="{y:g}" width="{w:g}" height="{h:g}" rx="{r:g}" class="{cls}"{s}/>'


# A label that starts with code (a service, a command, a file, a setting) keeps its source casing, as the
# brand's casing rule asks; any other label starts with a capital. Both are marked on the element that holds
# the words, where brand-lint reads them: a wrapped line as a continuation, code as explicit.
CODE = re.compile(r"^(<|k3s|kubeconfig|kube-system|frontend|backend|platform-backend|ingest-queue|queue|nginx|"
                  r"cloudflared|terraform|make |cloud =|checks\.sh|emulate_machine)")


def text(x: float, y: float, lines: str | Sequence[str], cls: str = "", anchor: str = "start", lh: float = 20,
         code: bool = False) -> str:
    rows = [lines] if isinstance(lines, str) else list(lines)
    code = code or cls in ("m", "mm") or bool(CODE.match(rows[0]))
    if not code:
        rows[0] = rows[0][:1].upper() + rows[0][1:]
    spans = "".join(
        f'<tspan x="{x:g}" dy="{0 if i == 0 else lh:g}"'
        f'{case(code, i)}>{escape(t)}</tspan>'
        for i, t in enumerate(rows)
    )
    return f'<text x="{x:g}" y="{y:g}" class="{cls}" text-anchor="{anchor}">{spans}</text>'


def case(code: bool, line: int) -> str:
    if code:
        return ' data-brand-case="explicit"'
    return ' data-brand-case="continuation"' if line else ""


def path(d: str, cls: str = "w", arrow: str = "") -> str:
    end = ' marker-end="url(#a)"' if arrow else ""
    return f'<path d="{d}" class="{cls}"{end}/>'


def line(x1: float, y1: float, x2: float, y2: float, cls: str = "w", arrow: str = "") -> str:
    return path(f"M{x1:g},{y1:g} L{x2:g},{y2:g}", cls, arrow)


def circle(cx: float, cy: float, r: float, cls: str = "", style: str = "") -> str:
    s = f' style="{style}"' if style else ""
    return f'<circle cx="{cx:g}" cy="{cy:g}" r="{r:g}" class="{cls}"{s}/>'


def badge(cx: float, cy: float, label: str, r: float = 12) -> str:
    return circle(cx, cy, r, "", "fill:var(--accent)") + text(cx, cy + 5, label, "on", "middle")


def cross(cx: float, cy: float, s: float = 9) -> str:
    return line(cx - s, cy - s, cx + s, cy + s, "no") + line(cx - s, cy + s, cx + s, cy - s, "no")


def cylinder(x: float, y: float, w: float, h: float, fills: Sequence[str], opacity: float = 0.35) -> str:
    """A database, its body striped one band a fill: tenants sharing one store show as interleaved rows."""
    ry = 9
    clip = f"c{int(x)}x{int(y)}"
    body = f"M{x:g},{y + ry:g} v{h - 2 * ry:g} a{w / 2:g},{ry} 0 0 0 {w:g},0 v{-(h - 2 * ry):g}"
    band = (h - ry) / len(fills)
    stripes = "".join(
        f'<rect x="{x:g}" y="{y + ry + i * band:g}" width="{w:g}" height="{band + 0.5:g}" '
        f'style="fill:{f};fill-opacity:{opacity}"/>'
        for i, f in enumerate(fills)
    )
    return (
        f'<clipPath id="{clip}"><path d="{body} z"/></clipPath>'
        f'<path d="{body} z" style="fill:var(--card)"/><g clip-path="url(#{clip})">{stripes}</g>'
        f'<path d="{body}" style="fill:none;stroke:var(--frame)"/>'
        f'<ellipse cx="{x + w / 2:g}" cy="{y + ry:g}" rx="{w / 2:g}" ry="{ry}" style="fill:var(--card);stroke:var(--frame)"/>'
    )


def chip_width(label: str, letter: str = "") -> float:
    return (38 if letter else 14) + MONO * len(label) + 14


def chip(x: float, y: float, label: str, colour: str, letter: str = "", cls: str = "mm") -> str:
    out = rect(x, y, chip_width(label, letter), 34, "card", 17, f"stroke:{colour};stroke-width:var(--lc-stroke)")
    if letter:
        out += circle(x + 19, y + 17, 11, "", f"fill:{colour}") + text(x + 19, y + 22, letter, "on", "middle")
    return out + text(x + (38 if letter else 14), y + 22, label, cls)


def svg(height: float, body: str) -> str:
    return f'<svg class="fig" width="{W}" height="{height:g}" viewBox="0 0 {W} {height:g}">{DEFS}{body}</svg>'


def page(eyebrow: str, title: str, sub: str, body: str, source: str) -> str:
    return (
        f'<div class="canvas">{STYLE}<header><div class="eyebrow"><span data-brand-case="explicit">modules/lite</span>'
        f'<span class="of">{escape(eyebrow)}</span></div><h1>{escape(title)}</h1><p class="sub">{escape(sub)}</p>'
        f'<!--flag--></header>{body}<footer><!--logo--><span data-brand-case="explicit">{escape(source)}</span></footer></div>'
    )


# ---- sources: every number comes from where the docs or the code keep it --------------------------


def doc(name: str) -> str:
    return (LITE / name).read_text()


def md_table(name: str, after: str) -> list[list[str]]:
    """The first markdown table at or after the line holding `after`, without its header and rule."""
    body = doc(name)
    rows: list[list[str]] = []
    for raw in body[body.index(after) :].splitlines():
        if raw.startswith("|"):
            rows.append([c.strip() for c in raw.strip("|").split("|")])
        elif rows:
            break
    return [r for r in rows[1:] if not set(r[0]) <= set(":-")]


def number(cell: str) -> float:
    return float(re.sub(r"[^\d.]", "", cell.split()[0]))


def mib(cell: str) -> float:
    m = re.match(r"([\d.,]+)\s*(MiB|GiB)", cell.replace("*", ""))
    if not m:
        raise SystemExit(f"no memory in {cell!r}")
    return float(m[1].replace(",", "")) * (1024 if m[2] == "GiB" else 1)


def millicores(cell: str) -> float:
    m = re.match(r"([\d.]+)(m| vCPU)", cell.replace("*", ""))
    if not m:
        raise SystemExit(f"no CPU in {cell!r}")
    return float(m[1]) * (1 if m[2] == "m" else 1000)


SIZES_HEAD = "| `size` | Machine | Peak runs/s | Runs a day"


def sizes() -> list[dict[str, float | str]]:
    """SIZING.md, The sizes: each box's machine, rate, requests of allowed and volumes."""
    out: list[dict[str, float | str]] = []
    for row in md_table("SIZING.md", SIZES_HEAD):
        cpu, mem, disk = (float(v.replace(",", "")) for v in re.findall(r"([\d.,]+) (?:vCPU|GiB)", row[1]))
        (cpu_req, cpu_allowed), (mem_req, mem_allowed) = re.findall(r"([\d.]+) of ([\d.]+)", row[4])
        out.append({
            "box": row[0].strip("`"), "machine": row[1], "cpu": cpu, "mem": mem, "disk": disk, "rate": number(row[2]),
            "traces": float(re.search(r"\(([\d.]+) traces?/s\)", row[2])[1]),  # type: ignore[index]
            "cpu_req": float(cpu_req), "cpu_allowed": float(cpu_allowed), "mem_req": float(mem_req),
            "mem_allowed": float(mem_allowed), "volumes": number(row[5]), "object_store": number(row[6]),
        })
    return out


def largest_runs() -> float:
    """The runs a second the largest size is sized for (SIZING.md, The sizes)."""
    return max(float(r["rate"]) for r in sizes())


def largest_traces() -> float:
    """The traces a second the largest size is sized for (SIZING.md, The sizes)."""
    return max(float(r["traces"]) for r in sizes())


def system_gi() -> float:
    m = re.search(r"volumes \+ (\d+) GiB system", doc("SIZING.md"))
    if not m:
        raise SystemExit("SIZING.md no longer says what the system keeps of a one-disk box")
    return float(m[1])


def install_step(label: str) -> str:
    """A box step's label, refused if box/machine/install.sh no longer runs a step by that name."""
    if not re.search(rf"^\s*run {label} ", doc("box/machine/install.sh"), re.M):
        raise SystemExit(f"box/machine/install.sh has no step {label}: the install figure is out of date")
    return label


def release_order() -> list[str]:
    src = doc("install/releases.tf")
    return re.findall(r'"([a-z-]+)"', src[src.index("release_order = concat(") :].split("\n  )")[0])


# ---- where Lite fits -----------------------------------------------------------------------------


def full_deployment() -> list[str]:
    o = [rect(0, 0, 716, 720, "frame", 16), text(24, 40, "A full deployment", "hl"),
         text(24, 66, "The cloud modules; the bare-metal module on a cluster", "b")]
    for i, c in enumerate(TENANTS):
        o += [chip(24 + i * 168, 96, "Organization", c, "ABCD"[i], ""),
              line(100 + i * 168, 130, 100 + i * 168, 178, "w", "w")]
    o += [rect(24, 184, 668, 196, "card", 12), text(44, 214, "One LangSmith install, shared by every tenant", "cap")]
    services = [("platform-backend", "2 to 10, HPA"), ("ingest-queue", "3 to 10, KEDA"),
                ("backend", "3 to 10, HPA"), ("SmithDB", "a pod per role")]
    for i, (name, n) in enumerate(services):
        x = 44 + i * 162
        o += [rect(x + 10, 238, 150, 104, "card", 8), rect(x + 5, 243, 150, 104, "card", 8),
              rect(x, 248, 150, 104, "card", 8), text(x + 14, 280, name, "hs"), text(x + 14, 306, n, "mm")]
    o += [line(x, 380, x, 432, "w", "w") for x in (130, 358, 586)]
    o += [rect(24, 438, 668, 196, "card", 12), text(44, 466, "Managed stores, outside the cluster, shared", "cap")]
    for i, (name, where) in enumerate((("Postgres", "RDS, Cloud SQL"), ("Redis", "ElastiCache, Memorystore"),
                                       ("Object storage", "S3, GCS, Azure Blob"))):
        x = 60 + i * 222
        o += [cylinder(x, 484, 150, 90, list(TENANTS) * 3), text(x, 600, name, "hs"), text(x, 620, where, "b")]
    return o + [text(24, 668, "Separation is logical: each tenant's rows sit beside the others' in one database.", "b"),
                text(24, 694, "Scales out, highly available, managed backups, every product.", "b")]


def lite_silos(x0: float) -> list[str]:
    o = [rect(x0, 0, 716, 720, "frame", 16), text(x0 + 24, 40, "LangSmith Lite", "hl"),
         text(x0 + 24, 66, "modules/lite: a Lite a tenant, on a box or a cluster", "mm")]
    for i, c in enumerate(TENANTS):
        sx, letter = x0 + 24 + i * 171, "ABCD"[i]
        o += [rect(sx, 96, 155, 538, "card", 12, f"stroke:{c};stroke-width:var(--lc-stroke)"),
              circle(sx + 24, 124, 12, "", f"fill:{c}"), text(sx + 24, 129, letter, "on", "middle"),
              text(sx + 44, 130, f"Tenant {letter}", "h"), rect(sx + 12, 152, 131, 112, "card", 8),
              text(sx + 24, 180, "LangSmith", "hs"), text(sx + 24, 204, ["Tracing only,", "a pod a service,", "sized to its load"], "b", lh=19)]
        for j, name in enumerate(("Postgres", "Redis", "RustFS")):
            o += [cylinder(sx + 12, 284 + j * 82, 131, 64, [c], 0.3), text(sx + 77, 330 + j * 82, name, "", "middle")]
        o += [rect(sx + 12, 540, 131, 28, "", 6, f"fill:{c};fill-opacity:0.45"),
              text(sx + 77, 559, "Its own disk", "", "middle"), text(sx + 77, 604, "Its own keys", "b", "middle")]
    return o + [text(x0 + 24, 668, "Separation is physical: its own processes, databases, disk and credentials.", "b"),
                text(x0 + 24, 694, f"Rated up to {largest_traces():g} traces/s ({largest_runs():g} runs/s) a Lite, tracing only; a box is one failure domain.", "b")]


def standard_vs_lite() -> str:
    return page(
        "Where Lite fits",
        "A full deployment keeps every tenant in one set of stores; Lite gives each tenant stores of its own",
        "Both run the same LangSmith chart and images. They differ in where the data lives, and so in what one "
        "tenant's data shares with another's.",
        svg(720, "".join(full_deployment() + lite_silos(756))),
        "ARCHITECTURE.md, Beside the other modules",
    )


# ---- one install, two shapes, every cloud ---------------------------------------------------------

DISK_NAME = {"io2": "io2", "PremiumV2_LRS": "Premium SSD v2", "hyperdisk-balanced": "Hyperdisk Balanced"}
CLOUD_COLS = [("baremetal", "Bare metal"), ("aws", "AWS"), ("azure", "Azure"), ("gcp", "Google Cloud")]
BACKUP = {"aws": ("daily snapshots", "AWS Backup for EKS"), "azure": ("Azure Backup", "Azure Backup for AKS"),
          "gcp": ("a snapshot schedule", "Backup for GKE")}
CLUSTER = {"aws": "EKS", "azure": "AKS", "gcp": "GKE"}


def yaml_doc(name: str) -> dict[str, Any]:
    return dict(yaml.safe_load(doc(name)))


def family(cloud: str) -> str:
    """The machine family a size takes on a cloud, from install/sizes.yaml: r7i, Esv5, n4-highmem."""
    machine = str(yaml_doc("install/sizes.yaml")["sizes"]["s"][cloud])
    m = re.match(r"Standard_E\d+s_(v\d)$", machine)
    return f"Es{m[1]}" if m else re.sub(r"[.-]\w+$", "", machine)


def disk_name(cloud: str) -> str:
    return DISK_NAME[str(yaml_doc("install/sizes.yaml")["data_disk"][cloud]["type"])]


def shape_cells(row: str) -> list[list[str]]:
    """Each cloud's cell for a row: what Lite runs on, the data disk, the backup."""
    if row == "box":
        cells = [["A Linux machine you have", "data_path, or its system disk", "backups: yours"]]
        kind = {"aws": "instance", "azure": "VM", "gcp": "instance"}
        return cells + [[f"An {family(c)} {kind[c]} Lite makes", f"{disk_name(c)} data disk", BACKUP[c][0]] for c, _ in CLOUD_COLS[1:]]
    cells = [["A cluster you run (existing)", "your classes, or existing_cloud", "backups: yours"]]
    return cells + [[f"{CLUSTER[c]}, which Lite makes", f"{disk_name(c)}, a class a size", BACKUP[c][1]] for c, _ in CLOUD_COLS[1:]]


def two_shapes() -> str:
    lw, cw, gap = 250, 288, 16
    rows = [("box", "A box", ["One Lite, one machine", "k3s, installed over ssh"], "box/", "var(--accent)"),
            ("cluster", "A cluster", ["Many Lites, each a tenant", "Helm, a tenant at a time"], "cluster/", "var(--good)")]
    o = []
    for j, (_, title) in enumerate(CLOUD_COLS):
        cx = lw + 20 + j * (cw + gap)
        o += [text(cx + 16, 28, title, "h"), text(cx + 16, 52, f"cloud = {CLOUD_COLS[j][0]}", "mm")]
    for i, (key, title, lines, folder, colour) in enumerate(rows):
        y = 76 + i * 214
        o += [rect(0, y, W, 198, "frame", 14), text(20, y + 46, title, "hl"), text(20, y + 76, lines, "b", lh=22),
              text(20, y + 160, folder, "m")]
        for j, cell in enumerate(shape_cells(key)):
            cx = lw + 20 + j * (cw + gap)
            o += [rect(cx, y + 16, cw, 166, "card", 10, f"stroke:{colour};stroke-width:var(--lc-stroke)"),
                  text(cx + 16, y + 50, cell[0], "hs"), cylinder(cx + 16, y + 74, 24, 30, [colour], 0.45),
                  text(cx + 52, y + 96, cell[1], "b", code=cell[1][:1].islower()), text(cx + 16, y + 150, cell[2], "mm")]
    y = 76 + 2 * 214
    o += [rect(0, y, W, 84, "key", 12), text(20, y + 34, "install/: one Lite, either shape", "h", code=True),
          text(20, y + 60, "A size is the same pods, volumes and retention on a box and on a tenant's node; only the platform beneath it changes.", "b")]
    return page(
        "One install, two shapes",
        "One Lite on every cloud: a machine of its own, or a tenant on a cluster Lite makes or you run",
        "A box's machine and data disk are the size's on each cloud; on a cluster each tenant's volumes are that same disk, "
        "a storage class a size, and the cloud's own backup service keeps them.",
        svg(y + 96, "".join(o)),
        "ARCHITECTURE.md, One install, two shapes; install/sizes.yaml",
    )


# ---- how it installs -----------------------------------------------------------------------------

LAPTOP = [("Ask what the settings lack", "lib/settings.py; NAME=value answers one", "card"),
          ("Resolve each chart line", "live Helm repos -> an exact version each", "card"),
          ("terraform plan", "size every pod and volume, check the fit, render the bundle", "card"),
          ("Show the plan, and ask once", "make plan stops here", "key"),
          ("terraform apply", "the credentials; on a cloud the machine first (box/aws, azure, gcp)", "card")]


def laptop_lane() -> list[str]:
    o = [text(0, 20, "On your laptop: bin/lite", "cap")]
    for i, (title, note, cls) in enumerate(LAPTOP):
        y = 44 + i * 96
        o += [rect(0, y, 600, 78, cls, 10), badge(34, y + 39, str(i + 1), 16), text(66, y + 33, title, "h"),
              text(66, y + 58, note, "mm" if note.startswith(("lib/", "make ")) else "b")]
        if i:
            o.append(line(34, y - 18, 34, y, "w"))
    return o + [
        path("M600,467 H668 Q680,467 680,455 V108 Q680,96 692,96 H770", "wa", "wa"),
        text(612, 506, ["One ssh session,", "sudo asked once:", "the bundle, the", "datastores chart", "and box/"], "b", lh=19),
        rect(0, 600, 600, 116, "card", 10), text(24, 632, "Nothing on the laptop talks to Kubernetes", "h"),
        text(24, 658, ["Terraform has no Kubernetes or Helm provider. The box installs itself", "with k3s's own controllers, and keeps running without the laptop."], "b", lh=21),
        rect(0, 736, 600, 82, "card", 10), text(24, 768, "A cluster: no machine of its own, no ssh", "h"),
        text(24, 794, "cluster/ makes the cluster, then installs each tenant with Helm", "b", code=True)]


BOX_STEPS = [("data", "On a cloud: the data disk, mounted at k3s's storage folder", "aws, azure, gcp"),
             ("k3s", "k3s at the pinned version", ""),
             ("node", "the node Ready", ""),
             ("machine", "every pod held to the size's machine", "emulate_machine"),
             ("fresh", "this install's releases, namespaces and volumes removed", "FRESH=1"),
             ("base", "namespaces, their policies, storage class, Traefik", ""),
             ("secrets", "every credential, applied server-side", ""),
             ("kubeconfig", "the ssh user's: the operator's, not admin", ""),
             ("datastores", "each release's HelmChart, in order:", ""),
             ("available", "every LangSmith deployment available", ""),
             ("retire", "what an earlier install had and this one lacks, removed", "")]


def releases_block(tx: float, y: float) -> tuple[list[str], float]:
    rels = release_order()
    rows = math.ceil(len(rels) / 3)
    height = 30 + rows * 50 + 30
    o = [rect(tx + 20, y - 10, W - tx - 20, height, "card", 10)]
    for i, rel in enumerate(rels):
        cx, cy = tx + 40 + (i % 3) * 214, y + 14 + (i // 3) * 50
        o += [rect(cx, cy, 184, 34, "key" if i < 2 else "card", 17), text(cx + 92, cy + 22, rel, "mm", "middle")]
        if i % 3:
            o.append(line(cx - 28, cy + 17, cx - 4, cy + 17, "w", "w"))
    o.append(text(tx + 40, y + height - 22, "the stores first; k3s's helm-controller runs each one's install Job", "b"))
    return o, height


def box_lane() -> list[str]:
    tx, y = 800, 96
    o = [text(780, 20, "On the box: box/machine/install.sh, as root", "cap"), circle(tx, 50, 7, "", "fill:var(--connector)"),
         text(tx + 24, 55, "checks.sh again: the preflight's checks", "")]
    for label, what, cond in BOX_STEPS:
        o += [line(tx, y - 38, tx, y - 10, "w"),
              circle(tx, y, 9, "", "fill:var(--bg);stroke:var(--connector);stroke-width:var(--lc-stroke);stroke-dasharray:3 3" if cond
                     else "fill:var(--accent)"),
              text(tx + 24, y + 5, what, ""), text(W, y + 5, install_step(label), "mm", "end")]
        if cond:
            o.append(chip(tx + 24 + 7.3 * len(what) + 16, y - 17, cond, "var(--warn-line)"))
        if label == "datastores":
            block, height = releases_block(tx, y + 34)
            o += block
            y += height + 34
        y += 58
    return o


def install() -> str:
    return page(
        "From make up to a running box",
        "The laptop plans and sends one bundle; the box installs itself, with root only for k3s",
        "Every step on the box is idempotent: a second make up changes only what differs, and one that stopped "
        "picks up where it did. A dashed step runs only when its setting asks.",
        svg(980, "".join(laptop_lane() + box_lane())),
        "lib/deploy.sh; box/machine/install.sh; install/releases.tf",
    )


# ---- how a trace moves ---------------------------------------------------------------------------

# x, y, radius, name, role, where the name goes (above or below)
NODES = {
    "sdk": (50, 110, 26, "An SDK", "sends runs", "above"), "ui": (50, 520, 26, "A reader", "the UI, the SDK", "below"),
    "traefik": (200, 320, 28, "Traefik", "the ingress", "below"), "frontend": (350, 320, 28, "frontend", "nginx", "below"),
    "pb": (500, 110, 32, "platform-backend", "answers 202", "above"), "backend": (500, 520, 32, "backend", "the API", "below"),
    "redis": (660, 110, 40, "Redis", "runs until ingested", "above"), "iq": (830, 110, 32, "ingest-queue", "drains Redis", "above"),
    "queue": (660, 320, 22, "queue", "the worker", "left"), "smithdb": (840, 330, 48, "SmithDB", "one pod", "below"),
    "rustfs": (1000, 110, 40, "RustFS", "two buckets", "above"), "pg": (660, 520, 40, "Postgres", "two databases", "below"),
    "cache": (1000, 520, 26, "query cache", "local disk", "below"),
}
STORES = {"redis", "pg", "rustfs", "cache"}
BADGE_AT = {"6": 0.3}
WRITES = [("1", "sdk", "traefik", 0), ("2", "traefik", "frontend", 0), ("3", "frontend", "pb", 0), ("4", "pb", "redis", 0),
          ("5", "redis", "iq", 0), ("6", "iq", "smithdb", 0), ("7", "smithdb", "pg", 0), ("8", "smithdb", "rustfs", 0)]
READS = [("ui", "traefik", 0), ("frontend", "backend", 0), ("backend", "smithdb", 30), ("backend", "pg", 0),
         ("smithdb", "cache", 0)]
KEY = [("1, 2", "An SDK sends a run through Traefik to frontend, the nginx in front of every request."),
       ("3", "On /runs, platform-backend accepts it and answers 202 at once."),
       ("4", "It keeps the run and a task in Redis, and a payload of 20 KiB or more in RustFS's blob bucket."),
       ("5, 6", "ingest-queue takes the task, writes the run to SmithDB, and deletes its payload from Redis, keeping a small record for late feedback."),
       ("7, 8", "SmithDB writes small segments, merges them into one every minute, records each in its metastore in Postgres, and stores its file in RustFS.")]


def edge(a: str, b: str, bend: float = 0) -> tuple[str, float, float]:
    x1, y1, r1 = NODES[a][:3]
    x2, y2, r2 = NODES[b][:3]
    dx, dy = x2 - x1, y2 - y1
    d = math.hypot(dx, dy)
    sx, sy, ex, ey = x1 + dx / d * r1, y1 + dy / d * r1, x2 - dx / d * (r2 + 4), y2 - dy / d * (r2 + 4)
    mx, my = (sx + ex) / 2 - dy / d * bend, (sy + ey) / 2 + dx / d * bend
    return f"M{sx:.1f},{sy:.1f} Q{mx:.1f},{my:.1f} {ex:.1f},{ey:.1f}", (sx + 2 * mx + ex) / 4, (sy + 2 * my + ey) / 4


def node_label(x: float, y: float, r: float, name: str, role: str, where: str) -> list[str]:
    if where == "left":
        return [text(x - r - 12, y - 2, name, "hs", "end"), text(x - r - 12, y + 16, role, "b", "end")]
    if where == "above":
        return [text(x, y - r - 30, name, "hs", "middle"), text(x, y - r - 12, role, "b", "middle")]
    return [text(x, y + r + 24, name, "hs", "middle"), text(x, y + r + 42, role, "b", "middle")]


def trace_key(x0: float) -> list[str]:
    o, y = [text(x0, 20, "A run written, in order", "cap")], 56
    for num, what in KEY:
        words, rows, cur = what.split(), [], ""
        for w in words:
            if len(cur) + len(w) > 44:
                rows.append(cur)
                cur = w
            else:
                cur = f"{cur} {w}".strip()
        rows.append(cur)
        o += [rect(x0, y - 17, 10 + MONO * len(num) + 10, 24, "", 12, "fill:var(--accent)"),
              text(x0 + 10, y, num, "on"), text(x0 + 70, y, rows, "", lh=20)]
        y += 20 * len(rows) + 22
    o += [text(x0, y + 14, "A read", "cap"),
          text(x0, y + 44, ["A reader reaches backend on /api, which asks SmithDB", "for runs (recent segments from its query cache)",
                            "and Postgres for orgs, projects and keys."], "b", lh=20),
          text(x0, y + 124, ["queue, LangSmith's background worker, reads Redis", "and Postgres beside the path."], "b", lh=20)]
    return o


def trace_path() -> str:
    o = [path("M532,124 C640,240 900,240 962,124", "wa", "wa"),
         text(745, 246, ["Payloads of", "20 KiB and more"], "b", "middle", lh=19)]
    o += [path(edge(a, b, bend)[0], "w") for a, b, bend in (("queue", "redis", 0), ("queue", "pg", 0))]
    o += [path(edge(a, b, bend)[0], "wr", "w") for a, b, bend in READS]
    o += [path(edge(a, b, bend)[0], "wa", "wa") for _, a, b, bend in WRITES]
    for num, a, b, bend in WRITES:
        _, mx, my = edge(a, b, bend)
        if num in BADGE_AT:  # a straight edge another crosses at its middle: its badge sits along it instead
            (x1, y1), (x2, y2), f = NODES[a][:2], NODES[b][:2], BADGE_AT[num]
            mx, my = x1 + (x2 - x1) * f, y1 + (y2 - y1) * f
        o.append(badge(mx, my, num))
    o.append(badge(712, 207, "4"))
    for key, (x, y, r, name, role, where) in NODES.items():
        fill = "var(--good)" if key in STORES else "var(--text-2)" if key in ("sdk", "ui") else "var(--accent)"
        o += [circle(x, y, r, "ball", f"fill:{fill};fill-opacity:{0.85 if key == 'smithdb' else 0.6}"),
              *node_label(x, y, r, name, role, where)]
    lg = 640
    o += [line(0, lg, 40, lg, "wa", "wa"), text(52, lg + 5, "a run written", "b"), line(200, lg, 240, lg, "wr", "w"),
          text(252, lg + 5, "a read", "b"), line(360, lg, 400, lg, "w"), text(412, lg + 5, "the worker", "b"),
          circle(560, lg, 10, "", "fill:var(--accent);fill-opacity:0.6"), text(578, lg + 5, "a service", "b"),
          circle(700, lg, 10, "", "fill:var(--good);fill-opacity:0.6"), text(718, lg + 5, "a store", "b")]
    return page(
        "How a trace moves",
        "A run is accepted at once, waits in Redis, and SmithDB writes it to RustFS; reads go to SmithDB and Postgres",
        "Every hop is inside one box, and each store holds one kind of data with one bound on it. make verify follows "
        "ten traces along the numbered path and names the hop where they stop.",
        svg(670, "".join(o + trace_key(1090))),
        "ARCHITECTURE.md, How a trace moves",
    )


# ---- tenants held apart, and where observability comes from ----------------------------------------

TENANT_ROWS = [
    ("{t}-ingress", ["Its own Traefik, class lite-{t}, and Let's Encrypt", "certificate; its RBAC only in its own namespaces"]),
    ("{t}", ["LangSmith and SmithDB; admits only its own", "namespaces, by name and langsmith-lite/instance={t}"]),
    ("{t}-data", ["Postgres, Redis and RustFS on its own Retain", "volumes; admits only {t} and {t}-observe"]),
]
SHARED = ["The API server and etcd", "The cluster network: policy is the wall", "The administrators and upgrades",
          "The license key", "One Terraform state"]


def tenant_column(x0: float, name: str, colour: str, node: str) -> list[str]:
    o = [rect(x0, 0, 520, 50, "track", 10), text(x0 + 20, 31, f"{name}.example.com, its own load balancer", "b", code=True),
         line(x0 + 260, 50, x0 + 260, 76, "wa", "wa")]
    for i, (ns, lines) in enumerate(TENANT_ROWS):
        y = 80 + i * 130
        o += [rect(x0, y, 520, 104, "card", 10, f"stroke:{colour};stroke-width:var(--lc-stroke)"),
              text(x0 + 20, y + 30, ns.format(t=name), "m"), text(x0 + 20, y + 58, [ln.format(t=name) for ln in lines], "b", lh=21)]
        o.append(line(x0 + 260, y + 104, x0 + 260, y + 126, "wa", "wa"))
    return o + [rect(x0, 470, 520, 70, "", 10, f"fill:{colour};fill-opacity:0.18;stroke:{colour}"), text(x0 + 20, 512, node, "")]


def tenants() -> str:
    o = tenant_column(0, "acme", "var(--accent)", "Its own node, labelled and tainted for acme alone")
    o += tenant_column(560, "globex", "var(--good)", "The shared pool, held apart by policy and credentials")
    o += [line(540, 84, 540, 440, "wg"), cross(540, 262)]
    o += [rect(1120, 0, W - 1120, 540, "frame", 14), text(1144, 40, "Shared by every tenant", "h")]
    for i, item in enumerate(SHARED):
        o += [circle(1150, 86 + i * 46, 5, "", "fill:var(--text-2)"), text(1166, 91 + i * 46, item, "b")]
    o += [text(1144, 330, ["The dashed line: no namespace of", "one tenant admits the other's."], "b", lh=22),
          text(1144, 410, ["Every tenant's pods are refused", "the node's metadata address."], "b", lh=22),
          text(1144, 480, ["Tenants whose namespaces would", "collide are refused at plan."], "b", lh=22)]
    return page(
        "Every tenant is held apart",
        "A tenant's ingress, namespaces, stores and credentials are its own; the control plane is what tenants share",
        "Two tenants on one cluster. Each namespace admits only its own tenant's, matched by name and instance label, and each "
        "tenant's Traefik routes and can read only what is its own.",
        svg(560, "".join(o)),
        "ARCHITECTURE.md, Every tenant is held apart; install/releases.tf; cluster/tenant",
    )


def repo_of(chart: str) -> str:
    return re.sub(r"^https://|\.github\.io/.*$|/charts$", "", str(yaml_doc("install/pins.yaml")["charts"][chart]["repo"]))


def obs_sources() -> list[tuple[str, list[str]]]:
    d = yaml_doc("install/pins.yaml")["dashboards"]
    return [
        ("langchain-ai/helm, at the chart's release tag", ["The LangSmith Self-Hosted dashboard", "SmithDB's scrape annotations"]),
        ("grafana.com", [f"Node Exporter Full {d['node']['id']}, revision {d['node']['revision']}",
                         f"Redis {d['redis']['id']} and PostgreSQL {d['postgres']['id']}"]),
        ("install/health.yaml", ["LangSmith's recommended SmithDB alerts", "and the bounds the plan sized"]),
        (f"{repo_of('prometheus')}, {repo_of('grafana')}", ["Prometheus, the exporters and Grafana", "as community charts"]),
    ]


def observability() -> str:
    o = [text(0, 20, "The sources, each at the installed version", "cap")]
    for i, (src, lines) in enumerate(obs_sources()):
        y = 40 + i * 128
        o += [rect(0, y, 470, 108, "card", 10), text(20, y + 32, src, "mm", code=True), text(20, y + 62, lines, "b", lh=21)]
    o += [text(540, 20, "On a box", "cap"), rect(540, 40, 520, 492, "frame", 14),
          rect(564, 64, 472, 110, "card", 10), text(584, 96, "Prometheus", "h"),
          text(584, 122, ["Scrapes every 15 s by the chart's annotations, the", "kubelet, node-exporter and the two exporters"], "b", lh=21),
          line(800, 174, 800, 204, "wa", "wa"),
          rect(564, 208, 472, 170, "key", 10), text(584, 240, "Grafana: the LangSmith Lite folder", "h"),
          text(584, 268, ["The health dashboard, an alert rule a signal", "The chart's own dashboard", "The three community dashboards",
                          "Alerts go where you point a contact point"], "b", lh=22),
          rect(564, 398, 472, 110, "card", 10), text(584, 430, "Mission Control", "h"),
          text(584, 456, ["Reads the install's namespaces, strictly read-only;", "a health view and a diagnostics bundle"], "b", lh=21)]
    o += [path("M470,94 C510,94 520,110 560,110", "wa", "wa"), path("M470,104 C515,150 520,250 560,260", "wa", "wa"),
          path("M470,222 C515,240 520,280 560,290", "wa", "wa"), path("M470,350 C515,350 520,320 560,320", "wa", "wa"),
          path("M470,478 C515,478 520,140 560,140", "wr", "w")]
    o += [text(1100, 20, "On a cluster", "cap"), rect(1100, 40, W - 1100, 492, "frame", 14, "stroke-dasharray:7 6;stroke-width:var(--lc-stroke)"),
          text(1124, 84, "Lite installs none of it", "h"),
          text(1124, 120, ["The cluster's own monitoring scrapes", "each tenant by the chart's annotations."], "b", lh=24),
          text(1124, 210, ["install/health.yaml is the list of", "signals and levels to alert on, each", "grouped by namespace, so one alert", "names one tenant."], "b", lh=24, code=True),
          text(1124, 350, ["Managed Prometheus on AWS, Azure", "and Google Cloud, or your own."], "b", lh=24)]
    return page(
        "Observability comes from upstream",
        "Every dashboard and scrape is read from upstream at the version the install runs; Lite adds one health dashboard",
        "On a box Lite installs the community charts and wires them to LangSmith's own dashboard, scrape values and recommended "
        "SmithDB alerts. On a cluster it installs none of it, and the cluster's monitoring reads the same annotations and signals.",
        svg(552, "".join(o)),
        "ARCHITECTURE.md, Observability; install/pins.yaml; install/values.tf",
    )


# ---- the sizes and the retention -----------------------------------------------------------------


def join(names: list[str]) -> str:
    return names[0] if len(names) == 1 else ", ".join(names[:-1]) + " and " + names[-1]


def size_bars(r: dict[str, float | str], y: float, label_w: float, bar_w: float) -> list[str]:
    sysg = system_gi()
    bars = [("CPU", float(r["cpu_req"]), float(r["cpu_allowed"]), float(r["cpu"]), "vCPU"),
            ("memory", float(r["mem_req"]), float(r["mem_allowed"]), float(r["mem"]), "GiB"),
            ("disk", float(r["volumes"]) + sysg, float(r["disk"]) * 0.8, float(r["disk"]), "GiB")]
    o = []
    for j, (name, used, allowed, total, unit) in enumerate(bars):
        by, k = y + 8 + j * 34, bar_w / total
        o += [text(label_w - 14, by + 19, name, "b", "end"), rect(label_w, by + 4, bar_w, 22, "track", 4),
              rect(label_w, by + 4, used * k, 22, "", 4, "fill:var(--accent);fill-opacity:0.6"),
              line(label_w + allowed * k, by, label_w + allowed * k, by + 30, "mark"),
              text(label_w + bar_w + 14, by + 20, f"{used:,g} of {allowed:,g} {unit}", "m")]
    return o


def size_rows() -> str:
    rows = sizes()
    label_w, bar_w = 360, W - 360 - 250
    o, y = [], 0.0
    for r in rows:
        rate = float(r["rate"])
        o += [text(0, y + 40, str(r["box"]), "hl", code=True), text(60, y + 36, f"{rate:g} run{'' if rate == 1 else 's'}/s", "m"),
              text(0, y + 68, str(r["machine"]), "mm"), *size_bars(r, y, label_w, bar_w)]
        y += 140
        o.append(line(0, y - 20, W, y - 20, "rule"))
    o += [rect(label_w, y + 4, 40, 18, "", 4, "fill:var(--accent);fill-opacity:0.6"),
          text(label_w + 52, y + 18, f"requested (disk: the volumes and the system's {system_gi():g} GiB)", "b"),
          line(label_w + 560, y, label_w + 560, y + 26, "mark"),
          text(label_w + 576, y + 18, "the most the plan allows: 85% of allocatable; 80% of the disk", "b")]
    def nearest(r: dict[str, float | str]) -> str:
        used = {"CPU": float(r["cpu_req"]) / float(r["cpu_allowed"]), "memory": float(r["mem_req"]) / float(r["mem_allowed"]),
                "the disk": (float(r["volumes"]) + system_gi()) / (float(r["disk"]) * 0.8)}
        return max(used, key=lambda k: used[k])
    by: dict[str, list[str]] = {}
    for r in rows:
        by.setdefault(nearest(r), []).append(str(r["box"]))
    parts = [f"{what} at {join(boxes) if len(boxes) < len(rows) else 'every size'}" for what, boxes in by.items()]
    return page(
        "The sizes",
        "Each size against its machine: nearest its allowance is " + "; ".join(parts),
        "At each size's rating and the default retention. Requests may reach 85% of what k3s leaves; the "
        "volumes and the system may fill 80% of the disk, the rest kept for images and so k3s never evicts.",
        svg(y + 40, "".join(o)),
        "SIZING.md, The sizes",
    )


# ---- the disk: each cloud's first disk against a provisioned one -----------------------------------

DISK_HEAD = "| Data disk | Load | Object writes/s | ms each"


def disk_rows() -> list[tuple[str, str, tuple[float, float] | None, float, bool]]:
    """SIZING.md, The disk: each soak's disk, where it ran, its object write's ms (a range on NVMe, None where
    not read), the share of runs it stored, and whether it held."""
    out = []
    for r in md_table("SIZING.md", DISK_HEAD):
        where = "bare metal" if "bare metal" in r[1] else r[1].split(",")[0]
        nums = [float(v) for v in re.findall(r"[\d.]+", r[3])]
        ms = (nums[0], nums[-1]) if nums else None
        stored = 1.0 if r[6] == "all" else (lambda a, b: a / b)(*(float(v.replace(",", "")) for v in re.findall(r"[\d,]+", r[6])))
        out.append((r[0], where, ms, stored, r[7] == "yes"))
    return out


def disk() -> str:
    rows = disk_rows()
    label_w, row_h, top = 430, 66, 50
    ax, aw = label_w + 20, 420
    bx = ax + aw + 80
    bw = W - bx - 70
    ms_max = math.ceil(max(m[1] for _, _, m, _, _ in rows if m) / 10) * 10
    h = top + row_h * len(rows)
    o = [text(ax, 24, "Each object write, in ms", "cap"), text(bx, 24, "Runs stored, of those sent", "cap")]
    for t in range(0, ms_max + 1, 10):
        o += [line(ax + t / ms_max * aw, top - 10, ax + t / ms_max * aw, h, "rule"), text(ax + t / ms_max * aw, h + 24, f"{t}", "mm", "middle")]
    for t in (0, 25, 50, 75, 100):
        o += [line(bx + t / 100 * bw, top - 10, bx + t / 100 * bw, h, "rule"), text(bx + t / 100 * bw, h + 24, f"{t}%", "mm", "middle")]
    for i, (name, where, ms, stored, held) in enumerate(rows):
        y = top + i * row_h
        fill = "fill:var(--accent);fill-opacity:0.85" if held else "fill:var(--warn-line);fill-opacity:0.55"
        o += [text(0, y + 22, name, "hs" if held else "", code=True), text(0, y + 44, where, "mm")]
        if ms is None:
            o.append(text(ax + 8, y + 30, "not read", "mm"))
        else:
            x0 = ax + (ms[0] / ms_max * aw if ms[0] != ms[1] else 0)
            o += [rect(x0, y + 8, max((ms[1] / ms_max * aw) - (x0 - ax), 3), 30, "", 4, fill),
                  text(ax + ms[1] / ms_max * aw + 8, y + 29, f"{ms[0]:g} to {ms[1]:g}" if ms[0] != ms[1] else f"{ms[1]:g}", "m")]
        o += [rect(bx, y + 8, stored * bw, 30, "", 4, fill), text(bx + stored * bw + 8, y + 29, f"{stored:.0%}", "m")]
    o += [rect(0, h + 52, 18, 18, "", 4, "fill:var(--accent);fill-opacity:0.85"), text(28, h + 66, "held its rating", "b"),
          rect(200, h + 52, 18, 18, "", 4, "fill:var(--warn-line);fill-opacity:0.55"), text(228, h + 66, "fell behind", "b")]
    worst = min(r[3] for r in rows)
    return page(
        "The disk",
        f"Without provisioned IOPS every cloud's disk fell behind at the rating, storing as few as {worst:.0%} of runs; io2 held every one",
        "Box s at 50 runs a second on each cloud's first disk, and on AWS's provisioned io2. SmithDB writes a flush's objects one after "
        "another and RustFS syncs each, so a write pays the disk's round trip many times while nothing on the machine is saturated.",
        svg(h + 84, "".join(o)),
        "SIZING.md, The disk; terraform#591; terraform#615",
    )


FIGURES: dict[str, Callable[[], str]] = {
    "standard-vs-lite": standard_vs_lite,
    "two-shapes": two_shapes,
    "install": install,
    "trace-path": trace_path,
    "tenants": tenants,
    "observability": observability,
    "sizes": size_rows,
    "disk": disk,
}


def draw(fonts_dir: Path | None, logos_dir: Path | None, draft: bool, only: list[str], keep: Path | None = None) -> list[str]:
    unknown = set(only) - set(FIGURES)
    if unknown:
        raise SystemExit(f"no figure {', '.join(sorted(unknown))}; the figures: {', '.join(FIGURES)}")
    fonts, missing = faces(fonts_dir)
    if missing and not draft:
        raise SystemExit(f"the brand faces are missing ({', '.join(missing)}): check out ps-ops-center and content-studio beside this repository (or set PS_OPS_CENTER and CONTENT_STUDIO), give --fonts DIR, or --draft")
    note = f"Drawn without the brand faces ({', '.join(missing)} missing); not for publishing." if missing else ""
    drawn = json.loads(RENDERED.read_text()) if RENDERED.is_file() else {}
    binary, names = chrome(), only or list(FIGURES)
    with tempfile.TemporaryDirectory() as tmp:
        for name in names:
            markup = FIGURES[name]()
            for theme in THEMES:
                html = Path(tmp) / f"{name}-{theme}.html"
                html.write_text(document(markup, theme, fonts, logo(logos_dir, theme), note))
                shoot(binary, html, HERE / f"{name}.png")
                if keep:
                    keep.mkdir(parents=True, exist_ok=True)
                    (keep / html.name).write_text(html.read_text())
            if not note:
                drawn[name] = hashlib.sha256(markup.encode()).hexdigest()
    RENDERED.write_text(json.dumps({n: drawn[n] for n in sorted(drawn) if n in FIGURES}, indent=2) + "\n")
    return names


def stale() -> list[str]:
    """The figures whose page no longer matches the one last drawn: a number or a step the docs or the
    code changed since. Needs no fonts and no Chrome, so make check runs it."""
    drawn = json.loads(RENDERED.read_text()) if RENDERED.is_file() else {}
    return [name for name, page_of in FIGURES.items() if drawn.get(name) != hashlib.sha256(page_of().encode()).hexdigest()]


if __name__ == "__main__":
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("--fonts", type=Path, help="the folder holding the brand's four font files")
    a.add_argument("--logos", type=Path, help="the folder holding langchain-on-dark.svg")
    a.add_argument("--draft", action="store_true", help="draw without the faces, labelled, and not recorded")
    a.add_argument("--keep-html", type=Path, help="also keep each page here, for the brand linter")
    a.add_argument("--check", action="store_true", help="draw nothing: fail if a figure no longer matches its sources")
    a.add_argument("names", nargs="*", help="the figures to draw; every one by default")
    x = a.parse_args()
    if x.check:
        behind = stale()
        if behind:
            raise SystemExit(f"stale figures: {', '.join(behind)}; draw them again (diagrams/draw.py, with the faces)")
        print(f"all {len(FIGURES)} figures match their sources")
        raise SystemExit(0)
    for n in draw(x.fonts, x.logos, x.draft, x.names, x.keep_html):
        print(f"drew diagrams/{n}.png")
