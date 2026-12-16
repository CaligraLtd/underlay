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


def editor(path, rows, hz):
    starts = [r for r in rows if r[0] == "edit"]
    ends = [r for r in rows if r[0] == "edited"]
    if len(starts) != 88 or len(ends) != 88 or not any(r[0] == "verified" for r in rows):
        raise ValueError(f"{path}: incomplete or unverified editor test")
    if len({r[5] for r in ends}) != 2:
        raise ValueError(f"{path}: expected two editor states")
    received, shown = [], []
    for i, (start, end) in enumerate(zip(starts, ends)):
        if (start[3] != i or end[4] != i or end[5] != ends[i % 2][5]
                or not start[1] <= end[3] <= end[2] <= end[1]):
            raise ValueError(f"{path}: mismatched edit {i}")
        if i >= 8:
            received.append(end[3] - start[1])
            shown.append(end[2] - start[1])
    info = json.loads((path / "editor.txt").read_text())
    return dict(name=path.name, hz=hz, editor=info['editor'], terminal=info['terminal'],
                actions=len(shown), receive_ms=[percentile(received, p) for p in (50, 95, 99, 100)],
                tick_ms=[percentile(shown, p) for p in (50, 95, 99, 100)],
                over_two_periods=sum(t * hz > 2e9 for t in shown))


def browser_bounds(rows):
    # A compositor may stop presenting during the static lead-in, or
    # continue to present the end card for several refreshes.
    samples = [r for r in rows if r[0] == "vsync"]
    ready = max((i for i, r in enumerate(samples) if r[5] == "ready"), default=-1)
    done = next((i for i, r in enumerate(samples) if r[5] == "done"), -1)
    if ready < 0 or done <= ready + 1:
        raise ValueError("Missing browser markers or scroll frames")
    return samples[ready + 1][1], samples[done][1]


def report(path):
    rows = json.loads((path / "trace.json").read_text())
    hz = int((path / "hz.txt").read_text()) if (path / "hz.txt").exists() else 60
    if (path / "editor.txt").exists():
        return editor(path, rows, hz)
    if any(row[0] == "action" for row in rows):
        return latency(path, rows, hz)
    marks = {r[0]: r[1] for r in rows if r[0] in ("animation", "closed", "idle", "pointer", "done")}
    browser = path / "browser.json"
    if browser.exists():
        marks["animation"], marks["closed"] = browser_bounds(rows)
    records = [line.split() for line in (path / "ticks.txt").read_text().splitlines()]
    ticks = [int(row[0]) for row in records]
    motion = path / "motion.txt"
    expected = int(motion.read_text()) if motion.exists() else 240
    if len(ticks) != expected or any(b <= a for a, b in zip(ticks, ticks[1:])):
        raise ValueError(f"{path}: incomplete or nonmonotonic client clock")
    # Leave out process startup, window effects and shutdown. Host and
    # guest time are different domains. Only compare within each clock.
    intervals = [b - a for a, b in zip(ticks[30:], ticks[31:])]
    end = marks["closed"] if "closed" in marks else marks["pointer"]
    steady = [r for r in rows if marks["animation"] + 1e9 < r[1] < end - .25e9]
    rings = [r for r in rows if r[0] == "ring" and r[1] < marks["animation"]]
    pixels = rings[-1][4] * rings[-1][5]
    frames = [r for r in steady if r[0] == "frame"]
    reports = [r for r in steady if r[0] == "vsync"]
    if not frames or len(reports) < 2:
        raise ValueError(f"{path}: insufficient steady frames")
    acknowledged = {(row[2], row[3]) for row in rows if row[0] == "vsync"}
    periods = [b[4] - a[4] for a, b in zip(reports, reports[1:])]
    extra = {}
    if browser.exists():
        extra["browser"] = json.loads(browser.read_text())
        if extra["browser"]["y"] != (expected - 1) * 8:
            raise ValueError(f"{path}: incomplete scroll")
    if all(len(row) == 4 for row in records):
        # GTK frame times are in microseconds, unlike the monotonic samples.
        gdk = [int(row[1]) for row in records[30:]]
        extra["gdk_step_us"] = Counter(b - a for a, b in zip(gdk, gdk[1:])).most_common(3)
        extra["gdk_complete"] = sum(int(row[2]) for row in records[30:])
        extra["gdk_refresh_us"] = Counter(int(row[3]) for row in records[30:]).most_common(3)
    if "pointer" in marks:
        moves = [r for r in rows if marks["pointer"] < r[1] < marks["done"]]
        extra.update(
            pointer_distinct=len({tuple(r[2:]) for r in moves if r[0] == "move"}),
            pointer_unchanged=sum(r[0] == "frame" and r[10] * r[11] == 0 for r in moves),
            pointer_full=sum(r[0] == "frame" and r[10] * r[11] == pixels for r in moves),
            pointer_shapes=sum(r[0] == "shape" for r in moves),
            pointer_moves=sum(r[0] == "move" for r in moves),
            pointer_frames=sum(r[0] == "frame" for r in moves),
        )
    stress = path / "swap.txt"
    if stress.exists():
        extra["swap_stress"] = stress.read_text()
    renderer = path / "renderer.txt"
    if renderer.exists():
        extra["renderer"] = renderer.read_text().strip()
    links = [r[2] for r in steady if r[0] == "link"]
    if links:
        if len(links) < 2 or any(a >= b for a, b in zip(links, links[1:])):
            raise ValueError(f"{path}: invalid display clock")
        extra["link_hz"] = round((len(links) - 1) * 1e9 / (links[-1] - links[0]), 2)
    if motion.exists():
        if any(not isinstance(r[5], int) for r in reports):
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
        idle_frames=sum(marks["idle"] < r[1] < marks["pointer"] for r in rows
                        if r[0] == "frame") if "idle" in marks else None,
    )


if __name__ == "__main__":
    for directory in sys.argv[1:]:
        print(json.dumps(report(Path(directory))))
