from collections import Counter
import os
import pathlib
import psutil
import random
import subprocess
import sys
import time

MEMORY_RESERVED_ABS = 20 * 1024 * 1024 * 1024
MEMORY_RESERVED_RATIO = 0.1
MAX_BOUND_CORES = 16
RESERVATION_SECONDS = 60
RESERVATION_NAME = "get-free-cores-reservation"
BOUND_TASK_STATUSES = (
    psutil.STATUS_RUNNING,
    psutil.STATUS_DISK_SLEEP,
    psutil.STATUS_WAKING,
    psutil.STATUS_WAITING,
)


def check_memory():
    memory = psutil.virtual_memory()
    reserved = max(memory.total * MEMORY_RESERVED_RATIO, MEMORY_RESERVED_ABS)
    return memory.available > reserved


def get_numa_count():
    node_dir = pathlib.Path("/sys/devices/system/node/")
    return len(list(node_dir.glob("node*")))


def get_physical_cores():
    count = psutil.cpu_count(logical=False)
    if count is None:
        raise RuntimeError("Failed to get physical core count")
    return set(range(count))


def get_usable_cores():
    return os.sched_getaffinity(0)


def iter_bound_processes():
    for proc in psutil.process_iter(["cpu_affinity", "status", "name"]):
        try:
            affinity = set(proc.info["cpu_affinity"] or ())
            if not affinity or len(affinity) > MAX_BOUND_CORES:
                continue
            status = proc.info["status"]
            active = status in BOUND_TASK_STATUSES
            if not active and status != psutil.STATUS_SLEEPING:
                continue

            for thread in proc.threads():
                if thread.id == proc.pid:
                    continue
                try:
                    affinity.update(os.sched_getaffinity(thread.id))
                    if not active:
                        active = psutil.Process(thread.id).status() in BOUND_TASK_STATUSES
                except (ProcessLookupError, PermissionError, psutil.NoSuchProcess, psutil.AccessDenied):
                    continue

            if len(affinity) <= MAX_BOUND_CORES and (
                active or (proc.info["name"] == "sleep" and proc.cmdline()[:1] == [RESERVATION_NAME])
            ):
                yield proc, affinity
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
            pass

def get_bound_core_counts():
    counts = Counter()
    for _, affinity in iter_bound_processes():
        counts.update(affinity)
    return counts


def detect(n):
    if n <= 0 or n > MAX_BOUND_CORES:
        raise ValueError(
            "Requested core count must be between 1 and %d" % MAX_BOUND_CORES
        )
    if not check_memory():  # fail-fast if no enough memory
        return (False, 0, 0, 0, 0)

    numa_count = get_numa_count()
    phy_cores = get_physical_cores()  # invariant, get once
    num_core = len(phy_cores)
    num_window = num_core // n
    candidates = phy_cores & get_usable_cores()  # invariant, get once
    bound_counts = get_bound_core_counts()  # initial counts, refreshed in the loop
    for i in random.sample(range(num_window), num_window):
        window = range(i * n, i * n + n)
        if not set(window).issubset(candidates):  # fail-fast
            continue
        if any(bound_counts[core] for core in window):
            continue

        success = False
        proc = subprocess.Popen(
            [RESERVATION_NAME, str(RESERVATION_SECONDS)],
            executable="sleep",
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            os.sched_setaffinity(proc.pid, window)

            time.sleep(random.uniform(0, 10))
            bound_counts = get_bound_core_counts()
            if proc.poll() is not None:
                continue
            if any(bound_counts[core] != 1 for core in window):
                continue

            # Do not kill reservation here, let it expire naturally.
            # success, numa_index, start_core, end_core, num_core
            result = (
                True,
                (int)(((i * n) % num_core) // (num_core // numa_count)),
                (int)(i * n),
                (int)(i * n + n - 1),
                num_core,
            )
            success = True
            return result
        finally:
            # Kill reservation if collision detected or reservation expired
            if not success:
                proc.terminate()
                proc.wait()
    return (False, 0, 0, 0, num_core)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        n = int(sys.argv[1])
    else:  # for inline mode, server.py will call a .format() to replace {n} with the actual value
        n = int("{n}")

    print(detect(n))
