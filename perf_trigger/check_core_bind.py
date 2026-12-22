#!/usr/bin/env python3
"""Show bound tasks for each physical core using the allocator's filters."""

import time

import psutil

from modules.get_free_cores import get_physical_cores, iter_bound_processes
from modules.utils import format_duration


def main():
    tasks_by_core = {core: [] for core in sorted(get_physical_cores())}
    now = time.time()

    for proc in iter_bound_processes():
        try:
            details = proc.as_dict(attrs=["username", "create_time"])
        except (psutil.NoSuchProcess, psutil.AccessDenied):
            details = {}
        started = details.get("create_time")
        elapsed = format_duration(max(0, now - started)) if started is not None else "?"
        task = "PID=%d %s [%s, user=%s, elapsed=%s]" % (
            proc.pid,
            proc.info["name"] or "?",
            proc.info["status"],
            details.get("username") or "?",
            elapsed,
        )
        for core in proc.info["cpu_affinity"]:
            if core in tasks_by_core:
                tasks_by_core[core].append(task)

    for core, tasks in tasks_by_core.items():
        print("Core %3d: %s" % (core, "; ".join(tasks) if tasks else "Idle"))


if __name__ == "__main__":
    main()
