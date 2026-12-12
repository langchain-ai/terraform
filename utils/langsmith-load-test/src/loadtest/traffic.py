"""Traffic: what a test sends, as one description. Three are named in params.yaml (load.traffic.<name>):

    simple       verify's check that traces flow: ten runs in a flat tree, each a size from the measured
                 mix, into one project with no metadata. Not a customer's traffic; it sizes nothing.
    application  an application built on a chat model and tools, as customers run one, over 20 projects
                 with 23 metadata keys a run.
    coding       a coding agent, calibrated to LangChain's own in production: about 1,300 runs a trace,
                 model calls of hundreds of KB.

Anyone's own traffic is a YAML or JSON file of the same keys: `--traffic my-traffic.yaml`. A key this
module does not know is refused, so a misspelt one never quietly sends the default.

    load-test-traffic [NAME|FILE ...]   each traffic's runs a trace and bytes a run, from 2,000 planned
                                        traces: what turns a box's runs a second into traces a second
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import yaml
from langsmith_sizing import params as sizing_params

from loadtest.payloads.agent import KIB, AgentModel, plan

TRAFFIC = ("simple", "application", "coding")
KEYS = {"tree", "projects", "project_skew", "metadata_keys", "batch_runs"}


class TrafficError(ValueError):
    pass


@dataclass(frozen=True)
class Traffic:
    name: str
    tree: AgentModel | None  # None: simple, a flat tree of the profile's runs a trace, each a size from its mix
    projects: int = 1
    project_skew: float = 1.0
    metadata_keys: int = 0
    batch_runs: int = 100

    def __post_init__(self) -> None:
        for key in ("projects", "batch_runs"):
            value = getattr(self, key)
            if isinstance(value, bool) or not isinstance(value, int) or value < 1:
                raise TrafficError(f"{self.name}: {key} must be a whole number of at least 1, got {value!r}")
        if isinstance(self.metadata_keys, bool) or not isinstance(self.metadata_keys, int) or self.metadata_keys < 0:
            raise TrafficError(f"{self.name}: metadata_keys must be a whole number of 0 or more, got {self.metadata_keys!r}")
        if not math.isfinite(self.project_skew) or self.project_skew < 0:
            raise TrafficError(f"{self.name}: project_skew must be 0 or more, got {self.project_skew!r}")

    def record(self) -> dict[str, Any]:
        """What a result keeps: the name and the parts that are not the tree (its params say the tree)."""
        return {"name": self.name, "tree": self.tree is not None, "projects": self.projects, "project_skew": self.project_skew,
                "metadata_keys": self.metadata_keys, "batch_runs": self.batch_runs}


def from_value(name: str, value: dict[str, Any]) -> Traffic:
    unknown = set(value) - KEYS
    if unknown:
        raise TrafficError(f"{name}: unknown keys {', '.join(sorted(unknown))}; a traffic has {', '.join(sorted(KEYS))}")
    try:
        tree = AgentModel.from_value(value["tree"]) if value.get("tree") else None
    except (KeyError, TypeError, ValueError) as error:
        raise TrafficError(f"{name}: tree is not a trace model ({error})") from error
    return Traffic(name, tree, int(value.get("projects", 1)), float(value.get("project_skew", 1.0)),
                   int(value.get("metadata_keys", 0)), int(value.get("batch_runs", 100)))


def load(spec: str) -> Traffic:
    """A named traffic from params.yaml, or a file describing one."""
    if spec in TRAFFIC:
        return from_value(spec, sizing_params.values(sizing_params.load())[f"load.traffic.{spec}"])
    path = Path(spec)
    if not path.is_file():
        raise TrafficError(f"traffic is one of {', '.join(TRAFFIC)} or a file describing one; {spec!r} is neither")
    try:
        value = yaml.safe_load(path.read_text())
    except (OSError, yaml.YAMLError) as error:
        raise TrafficError(f"cannot read traffic {path}: {error}") from error
    if not isinstance(value, dict):
        raise TrafficError(f"{path}: a traffic is a mapping of {', '.join(sorted(KEYS))}")
    return from_value(path.stem, value)


def describe(traffic: Traffic, simple_runs_per_trace: float, simple_kib_per_run: float, traces: int = 2000, seed: int = 20261129) -> dict[str, float]:
    """Runs a trace and KiB a run on average, from planned traces (no text is built): a box sized in runs
    a second takes runs a second / runs a trace traces a second of this traffic."""
    if traffic.tree is None:
        return {"runs_per_trace": simple_runs_per_trace, "kib_per_run": simple_kib_per_run}
    source = random.Random(f"{seed}:describe")
    plans = [plan(traffic.tree, source) for _ in range(traces)]
    runs = [r for p in plans for r in p.walk()]
    return {"runs_per_trace": len(runs) / traces, "kib_per_run": statistics.fmean(r.kib() for r in runs)}


def main(argv: list[str] | None = None) -> int:
    from loadtest.profile import from_params

    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("traffic", nargs="*", default=list(TRAFFIC))
    a.add_argument("--json", action="store_true", help="one JSON object a traffic, keyed by name")
    x = a.parse_args(argv)
    profile = from_params()
    total = sum(profile.mix.values())
    simple_kib = sum(w * (profile.sizes_kib[n][0] + profile.sizes_kib[n][1]) for n, w in profile.mix.items()) / total
    out = {}
    for spec in x.traffic:
        t = load(spec)
        out[t.name] = {**describe(t, profile.runs_per_trace, simple_kib), "projects": t.projects, "metadata_keys": t.metadata_keys}
    if x.json:
        print(json.dumps(out))
        return 0
    for name, d in out.items():
        print(f"{name:<12} {d['runs_per_trace']:8.1f} runs a trace  {d['kib_per_run'] * KIB / 1000:8.1f} KB a run  "
              f"{d['projects']:>3} projects  {d['metadata_keys']:>3} metadata keys")
    return 0
