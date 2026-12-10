#!/usr/bin/env python3
"""Summarize the macOS presentation probe's frame log."""
import argparse
import bisect
import json
import math
from pathlib import Path
import statistics


def summarize(records, idle):
    displayed = sorted({row["presented_t"] for row in records if row["presented_t"] > 0})
    samples = {"cold_key": [], "steady_key": [], "wheel": [], "animation_interval": [], "live_resize_interval": []}
    unavailable = {"pending": 0, "metal_reported_zero": 0, "out_of_order": 0}
    previous = None
    for row in sorted(records, key=lambda row: row["presented_t"]):
        shown = row["presented_t"]
        event = row.get("input_kind", "")
        received = row.get("input_t", 0)
        if shown <= 0:
            unavailable["pending" if shown == 0 else "metal_reported_zero"] += 1
            continue
        if event and received:
            if shown < received:
                unavailable["out_of_order"] += 1
            else:
                prior = bisect.bisect_right(displayed, received) - 1
                cold = prior < 0 or received - displayed[prior] >= idle
                group = "wheel" if event == "wheel" else "cold_key" if cold else "steady_key"
                samples[group].append((shown - received) * 1000)
        if previous is not None and shown > previous["presented_t"]:
            for key, group in (("animating", "animation_interval"), ("sync", "live_resize_interval")):
                if row.get(key) and previous.get(key):
                    samples[group].append((shown - previous["presented_t"]) * 1000)
        previous = row
    return {"samples": {name: describe(values) for name, values in samples.items()}, "unavailable": unavailable}


def describe(values):
    if not values:
        return {"count": 0}
    values.sort()
    return {
        "count": len(values),
        "p50_ms": round(statistics.median(values), 3),
        "p95_ms": round(values[math.ceil(0.95 * len(values)) - 1], 3),
        "max_ms": round(values[-1], 3),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("--idle", type=float, default=1.0, help="seconds without a presentation to classify a key as cold")
    args = parser.parse_args()
    if args.idle <= 0:
        parser.error("--idle must be positive")
    with args.trace.open() as trace:
        records = [json.loads(line) for line in trace if line.strip()]
    print(json.dumps(summarize(records, args.idle), indent=2))


if __name__ == "__main__":
    main()
