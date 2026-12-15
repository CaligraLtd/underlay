"""Summarize one or more result directories produced by compare.py."""
from collections import Counter
import json
from pathlib import Path
import sys


def percentile(values, p):
    if not values:
        raise ValueError("Empty trace")
    return round(sorted(values)[(len(values)*p + 99)//100 - 1] / 1e6, 3)


def report(path):
    rows = json.loads((path / "trace.json").read_text())
    marks = {r[0]: r[1] for r in rows if r[0] in ("animation", "pointer", "done")}
    ticks = [int(line.split()[0]) for line in (path / "ticks.txt").read_text().splitlines()]
    if len(ticks) != 240 or any(b <= a for a, b in zip(ticks, ticks[1:])):
        raise ValueError(f"{path}: incomplete or nonmonotonic client clock")
    # Leave out process startup, window effects and shutdown. Host and
    # guest time are different domains. Only compare within each clock.
    intervals = [b - a for a, b in zip(ticks[30:], ticks[31:])]
    steady = [r for r in rows if marks["animation"] + 1e9 < r[1] < marks["pointer"] - .25e9]
    frames = [r for r in steady if r[0] == "frame"]
    reports = [r for r in steady if r[0] == "vsync"]
    moves = [r for r in rows if marks["pointer"] < r[1] < marks["done"]]
    periods = [b[4] - a[4] for a, b in zip(reports, reports[1:])]
    return dict(
        name=path.name,
        tick_ms_p50_p95=[percentile(intervals, p) for p in (50, 95)],
        ticks_over_25ms=sum(t > 25e6 for t in intervals),
        flush_to_receive_ms_p95=percentile([r[1] - r[7] for r in frames], 95),
        frames=len(frames),
        partial=sum(r[10] * r[11] < 1920 * 1080 for r in frames),
        reported=len(reports),
        gaps_over_25ms=sum(t > 25e6 for t in periods),
        release_reasons=Counter(r[-1] for r in frames),
        pointer_moves=sum(r[0] == "move" for r in moves),
        pointer_frames=sum(r[0] == "frame" for r in moves),
    )


if __name__ == "__main__":
    for directory in sys.argv[1:]:
        print(json.dumps(report(Path(directory))))
