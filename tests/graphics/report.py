"""Summarize one or more result directories produced by compare.py."""
from collections import Counter
import json
from pathlib import Path
import sys


def percentile(values, p):
    if not values:
        raise ValueError("Empty trace")
    return round(sorted(values)[(len(values)*p + 99)//100 - 1] / 1e6, 3)


def latency(path, rows, hz):
    samples = {key: [] for key in ("key", "click", "wheel")}
    action = None
    for row in rows:
        if row[0] == "action":
            if action:
                raise ValueError(f"{path}: response missing for {action}")
            action = row
        elif action and row[0] == "vsync" and row[5] == action[4]:
            _, start, kind, i, _ = action
            if row[6] < start or row[4] < row[6]:
                raise ValueError(f"{path}: invalid response timestamp")
            if i >= 4:
                samples[kind].append((row[6] - start, row[4] - start))
            action = None
    if action or any(len(values) != 80 for values in samples.values()):
        raise ValueError(f"{path}: incomplete input test")
    guest = path / "draw.txt"
    draw = {}
    if guest.exists():
        values = [int(x) for x in guest.read_text().split()]
        if len(values) != 252:
            raise ValueError(f"{path}: missing guest draw")
        draw = dict(handler_to_draw_ms=[percentile(values[12:], p) for p in (50, 95, 99, 100)])
    return dict(name=path.name, hz=hz, **draw, actions={
        kind: dict(n=len(values), receive_ms=[percentile([v[0] for v in values], p) for p in (50, 95, 99, 100)],
                   tick_ms=[percentile([v[1] for v in values], p) for p in (50, 95, 99, 100)],
                   over_two_periods=sum(t * hz > 2e9 for _, t in values))
        for kind, values in samples.items()
    })


def report(path):
    rows = json.loads((path / "trace.json").read_text())
    hz = int((path / "hz.txt").read_text()) if (path / "hz.txt").exists() else 60
    if any(row[0] == "action" for row in rows):
        return latency(path, rows, hz)
    marks = {r[0]: r[1] for r in rows if r[0] in ("animation", "closed", "idle", "pointer", "done")}
    records = [line.split() for line in (path / "ticks.txt").read_text().splitlines()]
    ticks = [int(row[0]) for row in records]
    motion = path / "motion.txt"
    expected = int(motion.read_text()) if motion.exists() else 240
    if len(ticks) != expected or any(b <= a for a, b in zip(ticks, ticks[1:])):
        raise ValueError(f"{path}: incomplete or nonmonotonic client clock")
    # Leave out process startup, window effects and shutdown. Host and
    # guest time are different domains. Only compare within each clock.
    intervals = [b - a for a, b in zip(ticks[30:], ticks[31:])]
    end = marks.get("closed", marks["pointer"])
    steady = [r for r in rows if marks["animation"] + 1e9 < r[1] < end - .25e9]
    rings = [r for r in rows if r[0] == "ring" and r[1] < marks["animation"]]
    pixels = rings[-1][4] * rings[-1][5]
    frames = [r for r in steady if r[0] == "frame"]
    reports = [r for r in steady if r[0] == "vsync"]
    if not frames or len(reports) < 2:
        raise ValueError(f"{path}: insufficient steady frames")
    acknowledged = {(row[2], row[3]) for row in rows if row[0] == "vsync"}
    moves = [r for r in rows if marks["pointer"] < r[1] < marks["done"]]
    idle = [r for r in rows if marks.get("idle", marks["pointer"]) < r[1] < marks["pointer"]]
    periods = [b[4] - a[4] for a, b in zip(reports, reports[1:])]
    extra = {}
    if all(len(row) == 4 for row in records):
        # GTK frame times are in microseconds, unlike the monotonic samples.
        gdk = [int(row[1]) for row in records[30:]]
        extra["gdk_step_us"] = Counter(b - a for a, b in zip(gdk, gdk[1:])).most_common(3)
        extra["gdk_complete"] = sum(int(row[2]) for row in records[30:])
        extra["gdk_refresh_us"] = Counter(int(row[3]) for row in records[30:]).most_common(3)
    renderer = path / "renderer.txt"
    if renderer.exists():
        extra["renderer"] = renderer.read_text().strip()
    links = [r[2] for r in steady if r[0] == "link"]
    if links:
        if len(links) < 2 or any(a >= b for a, b in zip(links, links[1:])):
            raise ValueError(f"{path}: invalid display clock")
        extra["link_hz"] = round((len(links) - 1) * 1e9 / (links[-1] - links[0]), 2)
    if motion.exists():
        if any(r[5] is None for r in reports):
            raise ValueError(f"{path}: missing scroll marker")
        changes = [reports[0][4]]
        for a, b in zip(reports, reports[1:]):
            if a[5] != b[5]:
                changes.append(b[4])
        gaps = [b - a for a, b in zip(changes, changes[1:])]
        extra.update(
            changed_fps=round(len(gaps) * 1e9 / sum(periods), 2),
            repeats=len(reports) - len(changes),
            # A frozen last image never contributes a completed gap.
            trailing_unchanged_ms=round((reports[-1][4] - changes[-1]) / 1e6, 3),
            changed_gap_ms=[percentile(gaps, p) for p in (50, 95, 99, 100)] if gaps else [],
            steady_seconds=round(sum(periods)/1e9, 3),
        )
    return dict(
        name=path.name, hz=hz, **extra,
        tick_ms_p99_max=[percentile(intervals, p) for p in (99, 100)],
        report_gap_ms=[percentile(periods, p) for p in (50, 95, 99, 100)],
        empty_slots=sum(max(0, round(t * hz / 1e9) - 1) for t in periods),
        dropped=frames[-1][5] - frames[0][5],
        tick_ms_p50_p95=[percentile(intervals, p) for p in (50, 95)],
        ticks_over_25ms=sum(t > 25e6 for t in intervals),
        flush_to_receive_ms_p95=percentile([r[1] - r[7] for r in frames], 95),
        frames=len(frames),
        unchanged=sum(r[10] * r[11] == 0 for r in frames),
        partial=sum(0 < r[10] * r[11] < pixels for r in frames),
        reported=len(reports),
        unacknowledged=sum((r[3], r[6]) not in acknowledged for r in frames),
        gaps_over_25ms=sum(t > 25e6 for t in periods),
        release_reasons=Counter(r[-1] for r in frames),
        idle_frames=sum(r[0] == "frame" for r in idle) if "idle" in marks else None,
        pointer_unchanged=sum(r[0] == "frame" and r[10] * r[11] == 0 for r in moves),
        pointer_full=sum(r[0] == "frame" and r[10] * r[11] == pixels for r in moves),
        pointer_shapes=sum(r[0] == "shape" for r in moves),
        pointer_moves=sum(r[0] == "move" for r in moves),
        pointer_frames=sum(r[0] == "frame" for r in moves),
    )


if __name__ == "__main__":
    for directory in sys.argv[1:]:
        print(json.dumps(report(Path(directory))))
