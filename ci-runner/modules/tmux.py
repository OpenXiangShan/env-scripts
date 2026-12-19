from collections.abc import Callable, Collection, Sequence
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import time

from .common import ManagerError, execute
from .models import Instance, Operation, Pane, Process, RunnerDetails, RunnerState


def processes() -> dict[int, Process]:
    """Read process ancestry and command lines for the current user."""
    result: dict[int, Process] = {}
    user_id = os.geteuid()
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            if entry.stat().st_uid != user_id:
                continue
            status = (entry / "stat").read_text()
            fields = status[status.rfind(")") + 2 :].split()
            if fields[0] == "Z":
                continue
            result[int(entry.name)] = {
                "parent": int(fields[1]),
                "group": int(fields[2]),
                "command": (entry / "cmdline")
                .read_bytes()
                .replace(b"\0", b" ")
                .decode(errors="replace"),
            }
        except (OSError, ValueError, IndexError):
            continue
    return result


def descendants(pid: int, table: dict[int, Process]) -> set[int]:
    """Find a process and all of its current descendants."""
    found = {pid}
    while True:
        children = {child for child, value in table.items() if value["parent"] in found}
        expanded = found | children
        if expanded == found:
            return found
        found = expanded


def runner_directories(table: dict[int, Process]) -> dict[Path, set[int]]:
    """Index runner process cwd paths by each directory that contains them."""
    result: dict[Path, set[int]] = {}
    for pid, process in table.items():
        if not re.search(
            r"Runner\.(Listener|Worker)|(?:^|[/ ])(?:run|runsvc|run-helper)\.sh(?: |$)",
            process["command"],
        ):
            continue
        try:
            directory = Path(os.readlink(f"/proc/{pid}/cwd")).resolve()
        except FileNotFoundError:
            continue
        except PermissionError as error:
            raise ManagerError(
                f"Cannot verify runner process {pid}; stop it before proceeding"
            ) from error
        except OSError:
            continue
        for ancestor in (directory, *directory.parents):
            result.setdefault(ancestor, set()).add(pid)
    return result


def assert_no_unmanaged_process(
    path: Path,
    allowed: Collection[int] = (),
    table: dict[int, Process] | None = None,
    directories: dict[Path, set[int]] | None = None,
) -> None:
    """Reject runner processes using a directory outside managed ancestry."""
    path = Path(path).resolve()
    table = table if table is not None else processes()
    directories = directories if directories is not None else runner_directories(table)
    for pid in directories.get(path, set()) - set(allowed):
        if pid in table:
            raise ManagerError(
                f"Unmanaged runner process {pid} is using {path}; stop it first"
            )


def parse_runner_output(output: str, now: datetime | None = None) -> RunnerDetails:
    """Extract runner start, task state and results from timestamped output."""
    details: RunnerDetails = {
        "state": "unknown",
        "current_task": None,
        "started_at": None,
        "elapsed": None,
        "last_task": None,
        "result": None,
    }
    output = output.rsplit("Current runner version:", 1)[-1]
    current_time = now or datetime.now(timezone.utc)
    for line in output.splitlines():
        timestamp = None
        match = re.match(
            r"^\s*(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})):\s*(.*)$",
            line,
        )
        message = line.strip()
        if match:
            try:
                timestamp = datetime.fromisoformat(match[1])
            except ValueError:
                pass
            message = match[2]
        if message == "Listening for Jobs":
            if details["started_at"] is None and timestamp is not None:
                details["started_at"] = timestamp.astimezone().isoformat(
                    timespec="seconds"
                )
            details["state"] = "idle"
            details["current_task"] = None
            details["elapsed"] = None
        elif message.startswith("Running job:"):
            details["state"] = "busy"
            details["current_task"] = (
                message.removeprefix("Running job:").strip() or None
            )
            details["elapsed"] = (
                max(0, int((current_time - timestamp).total_seconds()))
                if timestamp
                else None
            )
        elif completed := re.fullmatch(
            r"Job (.+) completed with result: (\w+)", message
        ):
            details["state"] = "idle"
            details["current_task"] = None
            details["elapsed"] = None
            details["last_task"] = completed[1]
            details["result"] = {
                "succeeded": "Success",
                "success": "Success",
                "failed": "Failed",
                "canceled": "Cancelled",
                "cancelled": "Cancelled",
            }.get(completed[2].casefold(), completed[2])
    return details


class Tmux:
    """Control runner processes through identified tmux windows."""

    OOM_SCORE_ADJ = -200

    def __init__(self, root: Path, hostname: str) -> None:
        """Bind tmux resource names to a manager root and hostname."""
        self.root = root
        self.hostname = hostname
        self._output_cache: dict[str, str] = {}
        self._prioritized_pids: set[int] = set()
        self._prioritized_servers = False

    def key(self, name: str) -> str:
        """Derive a stable ownership key for a runner group."""
        return hashlib.sha256(
            f"{self.root}:{self.hostname}:{name}".encode()
        ).hexdigest()[:16]

    def session(self, name: str) -> str:
        """Build the tmux session name for a runner group."""
        return f"ci-{self.hostname}-{name}-{self.key(name)[:8]}"

    def call(
        self, *arguments: str, check: bool = True
    ) -> subprocess.CompletedProcess[str]:
        """Execute a tmux command and optionally check its exit status."""
        return execute(["tmux", *arguments], check=check)

    def begin_observation(self) -> None:
        """Discard pane output cached during the previous status query."""
        self._output_cache.clear()
        self._prioritized_pids.clear()
        self._prioritized_servers = False

    def panes(self) -> dict[tuple[str, int], Pane]:
        """Read all pane ownership metadata in one tmux request."""
        result = self.call(
            "list-panes",
            "-a",
            "-F",
            "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{@ci_key}\t#{@ci_index}\t#{@ci_path}\t#{pane_dead_status}\t#{pane_dead_signal}",
            check=False,
        )
        if result.returncode:
            if "no server running" in result.stderr or "No such file" in result.stderr:
                return {}
            raise ManagerError(f"Cannot inspect tmux: {result.stderr.strip()}")
        matches: dict[tuple[str, int], Pane] = {}
        for line in result.stdout.splitlines():
            fields = line.split("\t")
            if len(fields) != 9:
                continue
            (
                session,
                pane,
                pid,
                dead,
                key,
                runner_index,
                directory,
                dead_status,
                dead_signal,
            ) = fields
            if not key:
                continue
            try:
                identity = (key, int(runner_index))
                parsed: Pane = {
                    "id": pane,
                    "pid": int(pid),
                    "dead": dead == "1",
                    "session": session,
                    "path": directory,
                    "dead_status": dead_status,
                    "dead_signal": dead_signal,
                }
            except ValueError:
                continue
            if identity in matches:
                raise ManagerError(
                    f"Multiple tmux panes claim {key}[{runner_index}]"
                )
            matches[identity] = parsed
        return matches

    def pane(
        self,
        name: str,
        index: int,
        path: Path,
        panes: dict[tuple[str, int], Pane] | None = None,
    ) -> Pane | None:
        """Locate the pane matching a runner's ownership metadata."""
        all_panes = panes if panes is not None else self.panes()
        pane = all_panes.get((self.key(name), index))
        if pane and (
            pane["session"] != self.session(name)
            or str(path) != pane["path"]
        ):
            raise ManagerError(f"Conflicting tmux identity for {name}[{index}]")
        return pane

    def state(
        self,
        name: str,
        instance: Instance,
        pane: Pane | None = None,
        table: dict[int, Process] | None = None,
        directories: dict[Path, set[int]] | None = None,
    ) -> tuple[RunnerState, Pane | None]:
        """Observe runner activity from pane state, processes and output."""
        path = Path(instance["path"])
        if pane is None:
            pane = self.pane(name, instance["index"], path)
        if not pane or pane["dead"]:
            table = table if table is not None else processes()
            self.prioritize(table, pane)
            assert_no_unmanaged_process(path, table=table, directories=directories)
            return "stopped", pane
        table = table if table is not None else processes()
        family = descendants(pane["pid"], table)
        assert_no_unmanaged_process(path, family, table, directories)
        process = table.get(pane["pid"])
        if process and process["command"].strip() == "sleep 2147483647":
            self.prioritize(table, pane)
            return "stopped", pane
        if any(
            "Runner.Worker" in table[pid]["command"] for pid in family if pid in table
        ):
            self.prioritize(table, pane)
            return "busy", pane
        output = self._capture(pane)
        self.prioritize(table, pane)
        return parse_runner_output(output)["state"], pane

    def _capture(self, pane: Pane) -> str:
        """Capture a pane once per status query and reuse the result."""
        if pane["id"] not in self._output_cache:
            self._output_cache[pane["id"]] = self.call(
                "capture-pane", "-pJ", "-S", "-", "-t", pane["id"]
            ).stdout
        return self._output_cache[pane["id"]]

    def _adjust_oom_score(self, pid: int) -> None:
        """Prefer keeping a managed process during memory pressure when allowed."""
        path = Path(f"/proc/{pid}/oom_score_adj")
        try:
            current = int(path.read_text().strip())
            if current <= self.OOM_SCORE_ADJ:
                return
            path.write_text(f"{self.OOM_SCORE_ADJ}\n")
        except (OSError, ValueError):
            # Unprivileged users may be unable to lower the score. This is best effort.
            return

    def prioritize(
        self,
        table: dict[int, Process] | None = None,
        pane: Pane | None = None,
    ) -> None:
        """Lower OOM scores for tmux and a managed pane's process family."""
        table = table if table is not None else processes()
        managed = descendants(pane["pid"], table) if pane else set()
        if not self._prioritized_servers:
            for pid, process in table.items():
                if process["command"].strip() == "tmux" or re.search(
                    r"(?:^|/)tmux(?:: server| server)(?: |$)", process["command"]
                ):
                    self._adjust_oom_score(pid)
                    self._prioritized_pids.add(pid)
            self._prioritized_servers = True
        for pid in managed - self._prioritized_pids:
            self._adjust_oom_score(pid)
            self._prioritized_pids.add(pid)

    def _runner_command(self, proxy: Sequence[str]) -> str:
        """Wrap runner startup so child processes inherit the preferred OOM score."""
        command = shlex.join([*proxy, "./run.sh"])
        script = (
            f"if [ -w /proc/$$/oom_score_adj ]; then "
            f"echo {self.OOM_SCORE_ADJ} > /proc/$$/oom_score_adj 2>/dev/null || true; "
            f"fi; exec {command}"
        )
        return f"exec sh -c {shlex.quote(script)}"

    def start(self, name: str, instance: Instance, proxy: Sequence[str]) -> None:
        """Start a stopped runner without duplicating an active process."""
        path = Path(instance["path"])
        state, pane = self.state(name, instance)
        if state != "stopped":
            return
        command = self._runner_command(proxy)
        if pane:
            self.call("respawn-pane", "-k", "-t", pane["id"], "-c", str(path), command)
            self.prioritize()
            return
        session = self.session(name)
        target = f"={session}"
        existing = self.call("has-session", "-t", target, check=False).returncode == 0
        if existing:
            key = self.call(
                "show-options", "-v", "-t", session, "@ci_key"
            ).stdout.strip()
            if key != self.key(name):
                raise ManagerError(f"Refusing to reuse unowned tmux session {session}")
            result = self.call(
                "new-window",
                "-d",
                "-P",
                "-F",
                "#{pane_id}",
                "-t",
                f"{session}:",
                "-n",
                str(instance["index"]),
                "-c",
                str(path),
                "exec sleep 2147483647",
            )
        else:
            result = self.call(
                "new-session",
                "-d",
                "-P",
                "-F",
                "#{pane_id}",
                "-s",
                session,
                "-n",
                str(instance["index"]),
                "-c",
                str(path),
                "exec sleep 2147483647",
            )
            self.call("set-option", "-t", session, "@ci_key", self.key(name))
        pane_id = result.stdout.strip()
        self.call("set-option", "-w", "-t", pane_id, "remain-on-exit", "on")
        self.call(
            "set-option", "-w", "-t", pane_id, "@ci_index", str(instance["index"])
        )
        self.call("set-option", "-w", "-t", pane_id, "@ci_path", str(path))
        self.call("respawn-pane", "-k", "-t", pane_id, "-c", str(path), command)
        self.prioritize()

    def restart(
        self, name: str, instance: Instance, proxy: Sequence[str]
    ) -> None:
        """Replace one failed managed pane and start its runner again."""
        state, pane = self.state(name, instance)
        if state not in ("unknown", "error") and not (pane and pane["dead"]):
            return
        if pane and not pane["dead"]:
            self.call("kill-window", "-t", pane["id"], check=False)
        self.start(name, instance, proxy)

    def details(self, pane: Pane | None, state: RunnerState) -> RunnerDetails:
        """Capture task details and runner start time from tmux history."""
        details = parse_runner_output("")
        if pane is None or pane["dead"] or state == "stopped":
            return details
        output = self._capture(pane)
        return parse_runner_output(output)

    def tail(self, pane: Pane | None) -> str:
        """Capture the last five log lines without trailing empty pane rows."""
        if pane is None:
            return ""
        output = self._capture(pane)
        if pane["dead"]:
            output = re.sub(r"(?:^|\n)Pane is dead \([^\n]*\)\s*$", "", output)
        return "\n".join(output.rstrip().splitlines()[-5:])

    def failure(self, pane: Pane | None) -> str | None:
        """Describe an abnormal tmux process exit without changing lifecycle state."""
        if pane is None or not pane["dead"]:
            return None
        status = pane["dead_status"]
        signal = pane["dead_signal"]
        if signal:
            return f"Runner terminated by signal {signal}"
        if status and status != "0":
            return f"Runner exited with status {status}"
        return None

    def stop(
        self,
        name: str,
        instances: Sequence[Instance],
        operation: Operation,
        save: Callable[[], None],
        timeout: int | None = None,
        force: bool = False,
    ) -> None:
        """Stop runners after idle detection and persist stop progress."""
        started = time.monotonic()
        last_summary = None
        force_sent: dict[str, float] = {}
        while True:
            waiting = []
            for instance in instances:
                state, pane = self.state(name, instance)
                if state == "stopped":
                    if pane:
                        self.call("kill-window", "-t", pane["id"])
                    continue
                assert pane is not None
                waiting.append(f"{instance['name']}:{state}")
                index = str(instance["index"])
                stop_sent = operation.setdefault("stop_sent", {})
                identity = f"{pane['id']}:{pane['pid']}"
                if (force or state == "idle") and stop_sent.get(index) != identity:
                    self.call("send-keys", "-t", pane["id"], "C-c")
                    stop_sent[index] = identity
                    save()
                if force:
                    first_sent = force_sent.setdefault(identity, time.monotonic())
                    if time.monotonic() - first_sent >= 10:
                        table = processes()
                        for pid in sorted(
                            descendants(pane["pid"], table), reverse=True
                        ):
                            try:
                                os.kill(pid, signal.SIGKILL)
                            except ProcessLookupError:
                                pass
                        self.call("kill-window", "-t", pane["id"], check=False)
            if not waiting:
                return
            summary = ", ".join(waiting)
            if summary != last_summary:
                print(f"Waiting for stop: {summary}", flush=True)
                last_summary = summary
            if timeout is not None and time.monotonic() - started >= timeout:
                raise ManagerError(
                    "Stop timed out; progress was saved. Retry the same command to resume"
                )
            time.sleep(1)
