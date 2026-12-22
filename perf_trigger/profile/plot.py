#!/usr/bin/env python3
"""Draw SVG Gantt charts per current profile, using only the standard library.

Run ``python3 perf_trigger/profile/plot.py`` to write charts to profile/plots.
Use ``--parallelism N`` to limit concurrency; the default is unlimited.
Default paths are relative to this script, independent of the working directory.
Positive runtimes are seconds; zero or negative values are unmeasured and
excluded. Scheduling follows the runner's longest-runtime-first order, assuming
identical workers and no startup overhead.
"""

import argparse
import colorsys
from dataclasses import dataclass
import heapq
from html import escape
import json
import math
from pathlib import Path

PROFILE_DIR = Path(__file__).resolve().parent


@dataclass(frozen=True)
class Checkpoint:
    benchmark: str
    point: str
    duration: float


@dataclass(frozen=True)
class Task:
    checkpoint: Checkpoint
    lane: int
    start: float

    @property
    def end(self) -> float:
        return self.start + self.checkpoint.duration


def load_checkpoints(path: Path) -> tuple[list[Checkpoint], int]:
    """Read measured checkpoints, retaining JSON order for equal runtimes."""
    with path.open(encoding="utf-8") as source:
        profile = json.load(source)
    if not isinstance(profile, dict):
        raise ValueError(f"{path}: expected a JSON object")

    checkpoints = []
    skipped = 0
    for benchmark, points in profile.items():
        if not isinstance(points, dict):
            raise ValueError(f"{path}: expected checkpoint runtimes for {benchmark}")
        for point, runtime in points.items():
            try:
                duration = float(runtime)
            except (TypeError, ValueError):
                raise ValueError(
                    f"{path}: invalid runtime for {benchmark}/{point}: {runtime!r}"
                ) from None
            if isinstance(runtime, bool) or not math.isfinite(duration):
                raise ValueError(f"{path}: invalid runtime for {benchmark}/{point}")
            if duration <= 0:
                skipped += 1
            else:
                checkpoints.append(Checkpoint(benchmark, point, duration))

    if not checkpoints:
        raise ValueError(f"{path}: no measured checkpoints to plot")
    return checkpoints, skipped


def schedule(
    checkpoints: list[Checkpoint], parallelism: int | None = None
) -> list[Task]:
    """Start every task at zero, or dispatch to the earliest available worker."""
    if parallelism is not None and parallelism <= 0:
        raise ValueError("parallelism must be positive")
    ordered = sorted(
        checkpoints, key=lambda checkpoint: checkpoint.duration, reverse=True
    )
    if parallelism is None:
        return [Task(checkpoint, lane, 0.0) for lane, checkpoint in enumerate(ordered)]

    available = [(0.0, lane) for lane in range(min(parallelism, len(ordered)))]
    tasks = []
    for checkpoint in ordered:
        start, lane = heapq.heappop(available)
        task = Task(checkpoint, lane, start)
        tasks.append(task)
        heapq.heappush(available, (task.end, lane))
    return tasks


def time_ticks(makespan: float) -> tuple[float, list[float]]:
    """Return a 2%-padded axis maximum and evenly spaced ticks, in hours."""
    hours = makespan / 3600
    target = hours / 8
    magnitude = 10 ** math.floor(math.log10(target))
    step = next(
        factor * magnitude
        for factor in (1, 2, 5, 10)
        if factor * magnitude >= target
    )
    axis_hours = hours * 1.02
    count = math.floor(axis_hours / step)
    return axis_hours, [index * step for index in range(count + 1)]


def write_gantt(
    path: Path,
    name: str,
    tasks: list[Task],
    parallelism: int | None,
    axis_hours: float,
    ticks: list[float],
    skipped: int,
) -> None:
    """Render worker lanes with benchmark colors and per-checkpoint tooltips."""
    width, left, right, top = 1400, 85, 35, 80
    plot_width = width - left - right
    lanes = max(task.lane for task in tasks) + 1
    row_height = min(18, max(1.5, 960 / lanes))
    plot_height = lanes * row_height
    bottom = top + plot_height
    legend_top = bottom + 90
    benchmarks = sorted({task.checkpoint.benchmark for task in tasks})
    colors = {}
    for index, benchmark in enumerate(benchmarks):
        rgb = colorsys.hls_to_rgb((index * 0.618034) % 1, 0.46, 0.58)
        colors[benchmark] = "#{:02x}{:02x}{:02x}".format(*(round(c * 255) for c in rgb))
    height = legend_top + math.ceil(len(benchmarks) / 2) * 22 + 30
    makespan = max(task.end for task in tasks)
    mode = "Unlimited parallelism" if parallelism is None else f"Parallelism = {parallelism}"
    title = f"{name} | {mode}"
    description = (
        "Each bar is one checkpoint; colors identify benchmarks. "
        "Longest runtime first, identical workers, no startup overhead. "
        f"Excluded {skipped} unmeasured checkpoints (runtime <= 0)."
    )
    svg = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height:g}" '
        f'viewBox="0 0 {width} {height:g}" role="img" aria-labelledby="title desc">',
        f'<title id="title">{escape(title)}</title>',
        f'<desc id="desc">{escape(description)}</desc>',
        '<style>text { font-family: sans-serif; fill: #243447; font-size: 13px; } '
        '.task:hover { opacity: 0.65; } .grid { stroke: #e2e8f0; } </style>',
        f'<rect width="{width}" height="{height:g}" fill="white"/>',
    ]

    def text(x: float, y: float, label: str, attrs: str = "") -> None:
        svg.append(f'<text x="{x:g}" y="{y:g}" {attrs}>{escape(label)}</text>')

    text(left, 35, title, 'style="font-size:24px;font-weight:bold"')
    middle = top + plot_height / 2
    text(
        22,
        middle,
        "Checkpoint row" if parallelism is None else "Worker slot",
        f'text-anchor="middle" transform="rotate(-90 22 {middle:g})"',
    )

    scale = plot_width / (axis_hours * 3600)
    for tick in ticks:
        x = left + tick * 3600 * scale
        svg.append(
            f'<line class="grid" x1="{x:.3f}" y1="{top}" '
            f'x2="{x:.3f}" y2="{bottom:g}"/>'
        )
        text(x, bottom + 22, f"{tick:g}", 'text-anchor="middle"')
        text(x, top - 14, f"{tick:g}", 'text-anchor="middle"')

    row_step = max(1, math.ceil(lanes / 8))
    for lane in sorted(set(range(0, lanes, row_step)) | {lanes - 1}):
        y = top + (lane + 0.5) * row_height
        text(left - 10, y + 4, f"{lane + 1:,}", 'text-anchor="end"')
    for task in tasks:
        checkpoint = task.checkpoint
        x = left + task.start * scale
        y = top + task.lane * row_height
        tooltip = (
            f"{checkpoint.benchmark}/{checkpoint.point}\nWorker slot: {task.lane + 1}\n"
            f"Start: {task.start / 3600:.3f} h ({task.start:g} s)\n"
            f"End: {task.end / 3600:.3f} h ({task.end:g} s)\n"
            f"Runtime: {checkpoint.duration / 3600:.3f} h ({checkpoint.duration:g} s)"
        )
        svg.append(
            f'<rect class="task" x="{x:.3f}" y="{y:.3f}" '
            f'width="{checkpoint.duration * scale:.3f}" height="{row_height * 0.9:.3f}" '
            f'fill="{colors[checkpoint.benchmark]}"><title>{escape(tooltip)}</title></rect>'
        )

    finish_x = left + makespan * scale
    svg.append(
        f'<line x1="{finish_x:.3f}" y1="{top}" x2="{finish_x:.3f}" y2="{bottom:g}" '
        'stroke="#111827" stroke-dasharray="5 4"/>'
    )
    text(
        left + plot_width / 2, bottom + 47, "Elapsed time (hours)",
        'text-anchor="middle"',
    )
    text(left, legend_top - 10, "Benchmarks", 'style="font-weight:bold"')
    for index, benchmark in enumerate(benchmarks):
        x = left + (index % 2) * (plot_width / 2)
        y = legend_top + (index // 2) * 22
        svg.append(
            f'<rect x="{x:g}" y="{y:g}" width="12" height="12" '
            f'fill="{colors[benchmark]}"/>'
        )
        label = benchmark if len(benchmark) <= 72 else benchmark[:69] + "..."
        svg.append(f'<g><title>{escape(benchmark)}</title>')
        text(x + 20, y + 11, label, 'style="font-size:12px"')
        svg.append('</g>')
    svg.append('</svg>')
    path.write_text("\n".join(svg) + "\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--parallelism", type=int,
        help="Maximum concurrent checkpoints (default: unlimited)",
    )
    parser.add_argument(
        "--input-dir", type=Path, default=PROFILE_DIR / "current",
        help="Profile JSON directory (default: %(default)s)",
    )
    parser.add_argument(
        "--output-dir", type=Path, default=PROFILE_DIR / "plots",
        help="SVG output directory (default: %(default)s)",
    )
    args = parser.parse_args()
    if args.parallelism is not None and args.parallelism <= 0:
        parser.error("--parallelism must be positive")
    profiles = sorted(path for path in args.input_dir.glob("*.json") if path.is_file())
    if not profiles:
        parser.error(f"no JSON profiles found in {args.input_dir}")
    args.output_dir.mkdir(parents=True, exist_ok=True)
    for profile in profiles:
        try:
            checkpoints, skipped = load_checkpoints(profile)
        except (OSError, ValueError) as error:
            parser.error(str(error))
        tasks = schedule(checkpoints, args.parallelism)
        makespan = max(task.end for task in tasks)
        axis_hours, ticks = time_ticks(makespan)
        suffix = str(args.parallelism) if args.parallelism is not None else "unlimited"
        output = args.output_dir / f"{profile.stem}-{suffix}.svg"
        write_gantt(
            output, profile.stem, tasks, args.parallelism, axis_hours, ticks, skipped
        )
        print(
            f"{output}: {len(tasks)} checkpoints, finish {makespan / 3600:.2f} h; "
            f"{skipped} unmeasured excluded"
        )


if __name__ == "__main__":
    main()
