"""The settings a box cannot run without, asked once and kept in box/terraform.tfvars.

    python3 settings.py TFVARS [--interactive]

For each question in order, the answer is the first of: the value already in the tfvars; the same
name given on the command line (make up size=m ssh_host=lab1); the person's answer at the prompt
(--interactive). A name given on the command line replaces the value in the file, so the file always
says what the box is. Without a terminal, or with YES=1, nothing is asked: a setting with a default
keeps it, and one without (ssh_host, a domain) fails, listing the names to pass. The box's own settings
are top-level assignments; the Lite's (its size, retention, access) live in the lite = { ... } block,
whose every field install/variables.tf documents. Every other setting is optional and documented in
terraform.tfvars.example.
"""

import os
from pathlib import Path
import re
import sys
from dataclasses import dataclass
from typing import Callable, Dict, List, Optional, Tuple

Answers = Dict[str, str]

BOLD, DIM, YELLOW, CYAN, RED, OFF = (
    ("\033[1m", "\033[2m", "\033[33m", "\033[36m", "\033[31m", "\033[0m") if os.environ.get("LITE_COLOR") == "1" else ("",) * 6
)


@dataclass
class Question:
    key: str
    prompt: str
    default: Optional[str] = None  # None: required, nothing to fall back on
    choices: tuple = ()
    when: Callable[[Answers], bool] = lambda a: True
    kind: str = "string"  # string, number or list (a list of strings, typed comma-separated)
    pattern: str = ""
    note: str = ""  # printed once before the question is asked
    optional: bool = False  # Enter keeps Terraform's default, saved as empty so it is not asked again
    lite: bool = False  # a field of the lite = { ... } block, not a top-level assignment



PROVIDER = ("aws", "azure", "gcp")

QUESTIONS = [
    Question("cloud", "where the box comes from", "baremetal", ("baremetal", "aws", "azure", "gcp"),
             note="baremetal: a Linux machine you ssh to; aws: an EC2 instance this makes; azure: a VM this makes; "
                  "gcp: a Compute Engine instance this makes"),
    Question("ssh_host", "the machine's address, or an alias in ~/.ssh/config", when=lambda a: a["cloud"] == "baremetal"),
    Question("ssh_user", "the ssh user, with sudo (Enter: your ssh config's, or your own name)", "", when=lambda a: a["cloud"] == "baremetal", optional=True),
    Question("project", "the Google Cloud project ID", when=lambda a: a["cloud"] == "gcp", pattern=r"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"),
    Question("region", "the region (Enter: us-east-1 on AWS, eastus on Azure, us-central1 on Google Cloud)", "",
             when=lambda a: a["cloud"] in PROVIDER, optional=True),
    Question("admin_cidrs", "addresses allowed to ssh, comma-separated CIDRs", when=lambda a: a["cloud"] in PROVIDER, kind="list"),
    Question("size", "the size", "s", ("xs", "s", "m", "l", "xl"), lite=True,
             note="rated: xs 2 vCPU 16 GiB 2.5 traces/s (25 runs/s); s 4/32 5 (50); m 8/64 12 (125); l 16/128 25 (250); xl 32/256 50 (500) (SIZING.md, What each size carries)"),
    Question("short_ttl_days", "days a trace is kept", "7", kind="number", pattern=r"^[1-9][0-9]*$", lite=True,
             note="Retention sizes the disk more than anything else: choose what you must keep."),
    Question("long_ttl_days", "days an extended trace is kept, 14 or more", "30", kind="number", pattern=r"^[1-9][0-9]*$", lite=True),
    Question("access", "how LangSmith is reached", "localhost", ("localhost", "ip", "dns", "tunnel"), lite=True,
             note="localhost: nothing public, make access tunnels it over ssh; ip: HTTPS on the machine's address, "
                  "self-signed; dns: HTTPS on your domain, Let's Encrypt; tunnel: your domain through Cloudflare, "
                  "no port open (OPERATE.md, Reaching it)"),
    Question("domain", "LangSmith's domain", when=lambda a: a.get("access") in ("dns", "tunnel"), lite=True),
    Question("acme_email", "email for Let's Encrypt", when=lambda a: a.get("access") == "dns"),
    Question("dns_zone", "the zone holding the domain, for Lite to keep its record (Enter: you set the record)", "",
             when=lambda a: a.get("access") == "dns" and a["cloud"] in PROVIDER, optional=True,
             note="aws: the Route 53 hosted zone's id; azure: <resource group>/<zone>; gcp: the Cloud DNS zone's name"),
    Question("admin_email", "the first admin's login email", "admin@langsmith.lite", pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$", lite=True),
]

LINE = re.compile(r"^([a-z_]+)\s*=\s*(.*?)\s*(#.*)?$")
FIELD = re.compile(r"^\s+([a-z_]+)\s*=\s*(.*?)\s*(#.*)?$")
BLOCK = "lite = {"


def top_level_split(text: str) -> List[str]:
    """A one-line block's fields: split at the commas outside any braces, brackets or quotes."""
    parts, depth, quoted, start = [], 0, False, 0
    for i, c in enumerate(text):
        if c == '"' and (i == 0 or text[i - 1] != "\\"):
            quoted = not quoted
        elif not quoted and c in "{[":
            depth += 1
        elif not quoted and c in "}]":
            depth -= 1
        elif not quoted and c == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
    return parts + [text[start:]]


def lite_block(lines: List[str]) -> Tuple[int, int]:
    """(first, last) line of the lite = { ... } block, a one-line block written out first; (-1, -1) if none."""
    for i, line in enumerate(lines):
        if not line.startswith(BLOCK):
            continue
        inner = line[len(BLOCK):].rstrip()
        if inner.endswith("}"):
            fields = [f.strip() for f in top_level_split(inner[:-1].strip()) if f.strip()]
            lines[i:i + 1] = [BLOCK] + [f"  {f}" for f in fields] + ["}"]
            return i, i + len(fields) + 1
        depth = 1
        for j in range(i + 1, len(lines)):
            depth += lines[j].count("{") - lines[j].count("}")
            if depth == 0:
                return i, j
    return -1, -1


def read_tfvars(path: str) -> Answers:
    """The top-level assignments and the lite block's own fields: a value as written, its quotes taken off."""
    found: Answers = {}
    if not os.path.exists(path):
        return found
    lines = Path(path).read_text().splitlines()
    first, last = lite_block(lines)
    for i, line in enumerate(lines):
        m = FIELD.match(line) if first < i < last else LINE.match(line)
        if m and i != first and not (first < i < last and line.startswith("    ")):
            found[m.group(1)] = m.group(2).strip('"')
    return found


def hcl(q: Question, value: str) -> str:
    if q.kind == "number":
        return value
    if q.kind == "list":
        items = [v.strip().strip('"') for v in value.strip("[]").split(",") if v.strip()]
        return "[" + ", ".join(f'"{v}"' for v in items) + "]"
    return f'"{value}"'


def valid(q: Question, value: str) -> bool:
    if q.choices and value not in q.choices:
        return False
    return not q.pattern or re.match(q.pattern, value) is not None


def prompt(q: Question, default: Optional[str]) -> str:
    """The question's line: its key, what it asks, its choices, and its default (cut to fit)."""
    hint = f" ({', '.join(q.choices)})" if q.choices else ""
    shown = ""
    if default:
        shown = f" {DIM}[{default if len(default) < 40 else default[:37] + '...'}]{OFF}"
    return f"  {CYAN}{q.key:<22}{OFF} {q.prompt}{hint}{shown}: "


def accepted(q: Question, value: str) -> bool:
    """An answer stands when it is valid, or empty for a question that may be left empty."""
    return valid(q, value) if value else q.optional


def ask(q: Question, answers: Answers) -> str:
    default = answers.get("storage_class") if q.key == "scratch_storage_class" else q.default
    if q.note:
        print(f"\n  {YELLOW if q.key == 'short_ttl_days' else DIM}{q.note}{OFF}", file=sys.stderr)
    while True:
        value = input(prompt(q, default)).strip() or (default or "")
        if accepted(q, value):
            return value
        print(f"  {RED}not a valid {q.key}{OFF}" if value else f"  {RED}{q.key} is required{OFF}", file=sys.stderr)


class Invalid(Exception):
    """A value given as NAME=value that the question refuses."""


def answer(q: Question, in_file: Answers, answers: Answers, interactive: bool) -> Tuple[Optional[str], bool]:
    """(the answer, whether to write it): from the command line, the file, the person, or the default.
    None is an answer nobody gave to a question with no default."""
    given = os.environ.get(q.key)
    if given is not None:
        if not valid(q, given):
            raise Invalid(f"{q.key}={given} is not valid")
        return given, True
    if q.key in in_file:
        return in_file[q.key], False
    if interactive:
        return ask(q, answers), True
    # Terraform's own default applies, and nothing is written.
    return q.default, False


def settle(path: str, interactive: bool) -> int:
    in_file = read_tfvars(path)
    answers: Answers = {}
    write: Dict[str, str] = {}
    missing: List[str] = []
    for q in QUESTIONS:
        if not q.when(answers):
            continue
        try:
            value, new = answer(q, in_file, answers, interactive)
        except Invalid as e:
            print(f"  {RED}{e}{OFF}", file=sys.stderr)
            return 1
        if value is None:
            missing.append(q.key)
            continue
        answers[q.key] = value
        if new:
            write[q.key] = value
    if missing:
        print(f"\n  {RED}ERROR{OFF}  {shown(path)} has no {', '.join(missing)}", file=sys.stderr)
        print(f"         pass them once, e.g. make up {' '.join(k + '=...' for k in missing)}, or run make up at a terminal\n", file=sys.stderr)
        return 1
    save(path, {q.key: (hcl(q, write[q.key]), q.lite) for q in QUESTIONS if q.key in write})
    return 0


def place(lines: List[str], key: str, value: str, in_lite: bool) -> None:
    """One value at its line: replaced where it is, else added at the end of its part of the file (the
    lite block for the Lite's own, above the block for the box's)."""
    first, last = lite_block(lines)
    if in_lite and first < 0:
        lines += [BLOCK, "}"]
        first, last = len(lines) - 2, len(lines) - 1
    span = range(first + 1, last) if in_lite else [i for i in range(len(lines)) if not first <= i <= last]
    pattern = FIELD if in_lite else LINE
    at = next((i for i in span if (m := pattern.match(lines[i])) and m.group(1) == key), None)
    line = f"  {key} = {value}" if in_lite else f"{key} = {value}"
    if at is not None:
        lines[at] = line
    else:
        lines.insert(last if in_lite else (first if first >= 0 else len(lines)), line)


def save(path: str, values: Dict[str, Tuple[str, bool]]) -> None:
    """Each value at its own line, top-level or in the lite block, replaced where it is or added."""
    if not values:
        return
    lines = Path(path).read_text().splitlines() if os.path.exists(path) else [
        "# This install's settings, written by make plan and make up from their questions; its name is its folder's.",
        "# Edit freely; every other setting, with what it does: box/terraform.tfvars.example, box/variables.tf,",
        "# install/variables.tf.",
        "",
    ]
    for key, (value, in_lite) in values.items():
        place(lines, key, value, in_lite)
    old = os.umask(0o077)
    try:
        with open(path, "w") as f:
            f.write("\n".join(lines) + "\n")
    finally:
        os.umask(old)
    print(f"\n  {DIM}saved {', '.join(values)} in {shown(path)}{OFF}", file=sys.stderr)


def shown(path: str) -> str:
    """The settings file as a person finds it: from box/, installs/<name>/terraform.tfvars."""
    parts = Path(path).resolve().parts
    return "/".join(parts[parts.index("installs"):]) if "installs" in parts else os.path.basename(path)


if __name__ == "__main__":
    sys.exit(settle(sys.argv[1], "--interactive" in sys.argv[2:]))
