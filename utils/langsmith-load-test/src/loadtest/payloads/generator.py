"""The simple traffic's runs: each run's size drawn from the profile's mix, its input and output one field of
prose each."""

import random
import threading
from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any

from loadtest.draw import weighted_choice

from .english_text import generate_text

KIB = 1024


@dataclass(frozen=True)
class RunPayload:
    size_name: str
    inputs: dict[str, Any]
    outputs: dict[str, Any]
    input_bytes: int
    output_bytes: int


class PayloadGenerator:
    """Every run gets fresh text: a reused document would compress far better than real traces."""

    def __init__(self, mix: Mapping[str, float], sizes_kib: Mapping[str, tuple[float, float]], seed: int | None = None) -> None:
        self.mix = dict(mix)
        self.sizes_kib = dict(sizes_kib)
        self.random_source = random.Random(seed)
        self.lock = threading.Lock()

    def next_run(self) -> RunPayload:
        # Only the draw is serialized; the text, the expensive part, is built from a private
        # generator so worker threads generate in parallel (the order of draws still varies).
        with self.lock:
            size_name = weighted_choice(self.mix, self.random_source)
            source = random.Random(self.random_source.getrandbits(64))
        in_kib, out_kib = self.sizes_kib[size_name]
        text_in, text_out = generate_text(int(in_kib * KIB), source), generate_text(int(out_kib * KIB), source)
        return RunPayload(size_name, {"input": text_in}, {"output": text_out}, len(text_in.encode()), len(text_out.encode()))
