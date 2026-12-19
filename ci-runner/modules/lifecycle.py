from contextlib import nullcontext
from dataclasses import replace
from pathlib import Path
import shutil
from typing import Any

from . import github
from .cleanup import Cleaner
from .common import (
    ManagerError,
    atomic_json,
    execute,
    metadata,
    read_json,
    runner_name,
    verify_registration,
)
from .models import (
    Arguments,
    Group,
    Groups,
    GroupStatus,
    Instance,
    InstanceStatus,
    Operation,
    OperationItem,
    Owner,
    Status,
)
from .packages import Packages
from .preview import Preview
from .storage import Store
from .tmux import Tmux, assert_no_unmanaged_process, processes, runner_directories


class Manager:
    """Coordinate resumable runner lifecycle operations."""

    def __init__(self, root: Path) -> None:
        """Initialize storage, package management and tmux control."""
        self.root = root.resolve()
        self.store = Store(self.root)
        self.packages = Packages(self.root)
        self.tmux = Tmux(self.root, self.store.hostname)

    def identity(self, name: str, index: int) -> Owner:
        """Build the ownership marker for a runner index."""
        return {"hostname": self.store.hostname, "name": name, "index": index}

    def owned(self, name: str, instance: Instance) -> Path:
        """Verify directory ownership and return its canonical path."""
        path = Path(instance["path"])
        if path.is_symlink() or path.resolve() != path or not path.is_dir():
            raise ManagerError(
                f"Runner directory is missing or has changed identity: {path}"
            )
        if read_json(path / ".manager-owner.json") != self.identity(
            name, instance["index"]
        ):
            raise ManagerError(f"Runner directory is not owned by this group: {path}")
        return path

    def registered(self, name: str, instance: Instance, group: Group) -> dict[str, Any]:
        """Verify both directory ownership and runner registration."""
        path = self.owned(name, instance)
        return verify_registration(path, instance["name"], group["url"])

    def reserved_paths(self, name: str, group: Group) -> set[Path]:
        """Collect directories reserved by instances and pending changes."""
        paths = {
            Path(instance["path"]) for instance in self.store.instances(name, group)
        }
        operation = group.get("pending")
        if operation:
            for item in operation.get("items", []):
                paths.add(Path(item["path"]))
                new_name = item["new_name"]
                if new_name:
                    paths.add(Path(group["directory"]) / new_name)
        return paths

    def check_paths(self, name: str, group: Group, target: int, groups: Groups) -> None:
        """Reject occupied or overlapping paths before changing runners."""
        base = Path(group["directory"])
        if base == Path("/") or base.resolve() != base:
            raise ManagerError(
                "Runner base directory must be canonical and cannot be /"
            )
        own_paths = {instance["path"] for instance in self.store.instances(name, group)}
        other_paths: list[Path] = []
        for other_name, other in groups.items():
            if other_name != name:
                other_paths.extend(self.reserved_paths(other_name, other))
        for index in range(target):
            candidate = base / runner_name(name, self.store.hostname, index, target)
            if str(candidate) not in own_paths and (
                candidate.exists() or candidate.is_symlink()
            ):
                raise ManagerError(f"Target directory is already occupied: {candidate}")
            if any(
                candidate == other
                or candidate.is_relative_to(other)
                or other.is_relative_to(candidate)
                for other in other_paths
            ):
                raise ManagerError(
                    f"Runner directory overlaps another managed group: {candidate}"
                )
        for instance in self.store.instances(name, group):
            self.registered(name, instance, group)

    def check_existing_arguments(self, arguments: Arguments, group: Group) -> None:
        """Reject requested settings that conflict with an existing group."""
        supplied: tuple[tuple[str, object, object], ...] = (
            (
                "directory",
                str(arguments.directory) if arguments.directory else None,
                group["directory"],
            ),
            ("url", arguments.url, group["url"]),
            ("labels", arguments.labels, group["labels"]),
            ("proxy_command", arguments.proxy_command, group["proxy_command"]),
        )
        for key, value, current in supplied:
            if value is not None and value != current:
                raise ManagerError(
                    f"Existing group has a different {key}; create cannot modify it"
                )
        current_package = self.store.group_package(group)
        if arguments.runner_file and current_package:
            package = (
                self.packages.describe(arguments.runner_file)
                if arguments.dry_run
                else self.packages.select(arguments.runner_file)
            )
            if package["sha256"] != current_package["sha256"]:
                raise ManagerError(
                    "Use update to change an existing group's runner package"
                )

    def run(self, arguments: Arguments) -> Status | dict[str, Any] | None:
        """Dispatch a validated command while serializing state mutations."""
        if arguments.command == "status":
            return self.status(arguments.name, verbose=arguments.verbose)
        if arguments.command == "info":
            return self.info(arguments.name)
        if arguments.command == "clean":
            Cleaner(self.root).run(arguments.dry_run)
            return None
        if arguments.command == "import":
            context = (
                nullcontext(self.store.load())
                if arguments.dry_run
                else self.store.locked(arguments.name)
            )
            with context as groups:
                imported = self.import_group(arguments, groups)
            return {
                "command": arguments.command,
                "outcomes": [{"imported": imported}],
            }
        snapshot = self.store.load()
        names = (
            sorted(snapshot)
            if arguments.command in ("start", "stop", "restart-failure", "update")
            and not arguments.name
            else [arguments.name]
        )
        if not names:
            if arguments.dry_run:
                print("[DRY RUN] No runner groups found; no changes")
                return None
            return {"command": arguments.command, "outcomes": []}
        outcomes: list[dict[str, Any]] = []
        for name in names:
            context = (
                nullcontext(self.store.load())
                if arguments.dry_run
                else self.store.locked(name)
            )
            with context as groups:
                requested = replace(arguments, name=name)
                group = groups.get(name)
                if arguments.command == "create":
                    if group:
                        self.check_existing_arguments(requested, group)
                    else:
                        if not arguments.directory or not arguments.url:
                            raise ManagerError("First create requires --dir and --url")
                        group = {
                            "directory": str(arguments.directory),
                            "url": arguments.url,
                            "labels": arguments.labels or [],
                            "proxy_command": arguments.proxy_command or [],
                            "count": 0,
                            "package": None,
                        }
                if group is None:
                    if arguments.command == "remove" and arguments.count == 0:
                        if arguments.dry_run:
                            print("[DRY RUN] Group is already absent; no changes")
                        continue
                    raise ManagerError(f"Unknown runner group: {name}")
                pending = group.get("pending")
                target = (
                    arguments.count
                    if arguments.command in ("create", "remove")
                    else None
                )
                if pending and (
                    pending["kind"] != arguments.command
                    or pending.get("target") != target
                ):
                    raise ManagerError(
                        f"Group has unfinished {pending['kind']} operation (target={pending.get('target')}); retry that operation first"
                    )
                if arguments.dry_run:
                    if arguments.command == "restart-failure":
                        print(
                            f"[DRY RUN] Inspect failed runners in group {name} and restart them"
                        )
                    else:
                        Preview(self.store, self.packages, self.tmux).run(
                            requested, group, groups, self.check_paths, self.registered
                        )
                    continue
                before_count = group["count"]
                before_package = group.get("package")
                if arguments.command in ("create", "remove", "update"):
                    self.reconcile(requested, name, group, groups)
                elif arguments.command == "restart-failure":
                    outcomes.append(self.restart_failure(name, group))
                else:
                    outcomes.append(self.control(requested, name, group))
                    continue
                if arguments.command == "restart-failure":
                    continue
                after_count = group["count"] if name in groups else 0
                after_package = group.get("package") if name in groups else None
                old_info = self.store.data["packages"].get(before_package or "")
                new_info = self.store.data["packages"].get(after_package or "")
                if arguments.command == "create":
                    outcomes.append(
                        {
                            "name": name,
                            "created": max(0, after_count - before_count),
                            "already": min(before_count, after_count),
                            "total": after_count,
                        }
                    )
                elif arguments.command == "remove":
                    outcomes.append(
                        {
                            "name": name,
                            "removed": max(0, before_count - after_count),
                            "already": after_count,
                            "total": before_count,
                        }
                    )
                else:
                    already = (
                        after_count
                        if before_package is not None
                        and before_package == after_package
                        else 0
                    )
                    outcomes.append(
                        {
                            "name": name,
                            "updated": max(0, after_count - already),
                            "already": already,
                            "total": after_count,
                            "old_version": old_info["version"] if old_info else "unknown",
                            "new_version": new_info["version"] if new_info else "unknown",
                        }
                    )
        return {"command": arguments.command, "outcomes": outcomes}

    def reconcile(
        self, arguments: Arguments, name: str, group: Group, groups: Groups
    ) -> None:
        """Converge a group to its requested count or package version."""
        operation = group.get("pending")
        if operation is None:
            target = (
                arguments.count if arguments.command != "update" else group["count"]
            )
            if arguments.command == "create" and target < group["count"]:
                raise ManagerError(
                    "create cannot shrink a group; use remove --count <remaining>"
                )
            if arguments.command == "remove" and target > group["count"]:
                raise ManagerError("remove --count cannot exceed the current count")
            self.check_paths(name, group, target, groups)
            items: list[OperationItem] = []
            for instance in self.store.instances(name, group):
                expected = (
                    runner_name(name, self.store.hostname, instance["index"], target)
                    if instance["index"] < target
                    else None
                )
                if arguments.command == "update" or expected != instance["name"]:
                    items.append(
                        {
                            "index": instance["index"],
                            "name": instance["name"],
                            "path": instance["path"],
                            "old_name": instance["name"],
                            "new_name": expected,
                            "stage": "ready",
                        }
                    )
            for index in range(group["count"], target):
                expected = runner_name(name, self.store.hostname, index, target)
                items.append(
                    {
                        "index": index,
                        "name": expected,
                        "path": str(Path(group["directory"]) / expected),
                        "old_name": None,
                        "new_name": expected,
                        "stage": "allocate",
                    }
                )
            if (
                arguments.command in ("create", "remove")
                and items
                and not arguments.token
            ):
                raise ManagerError(
                    "--token is required for registration, removal or renaming"
                )
            if not items:
                return
            package = self.store.group_package(group)
            if arguments.command in ("create", "update"):
                runner_file = arguments.runner_file
                if arguments.command == "create" and group["count"] and runner_file:
                    supplied = self.packages.select(runner_file)
                    if package and supplied["sha256"] != package["sha256"]:
                        raise ManagerError(
                            "Use update to change an existing group's runner package"
                        )
                    package = supplied
                elif arguments.command == "update" or package is None:
                    package = self.packages.select(
                        runner_file, latest=arguments.command == "update"
                    )
                else:
                    self.packages.verify(package)
                if arguments.command == "update":
                    if group["package"] == package["sha256"]:
                        return
                elif group["count"] and group["package"] != package["sha256"]:
                    affected_indices = {item["index"] for item in items}
                    for instance in self.store.instances(name, group):
                        if instance["index"] not in affected_indices:
                            items.append(
                                {
                                    "index": instance["index"],
                                    "name": instance["name"],
                                    "path": instance["path"],
                                    "old_name": instance["name"],
                                    "new_name": instance["name"],
                                    "stage": "ready",
                                }
                            )
            resume = []
            for item in items:
                if (
                    item["old_name"] is not None
                    and self.tmux.state(name, item)[0] != "stopped"
                ):
                    resume.append(item["index"])
            operation = {
                "kind": arguments.command,
                "target": (
                    arguments.count
                    if arguments.command in ("create", "remove")
                    else None
                ),
                "final_count": target,
                "phase": "stopping",
                "resume": resume,
                "items": items,
                "package": self.store.remember(package) if package else None,
            }
            group["pending"] = operation
            groups[name] = group
            self.store.save()
        else:
            if (
                operation["kind"] in ("create", "remove")
                and operation["phase"] != "restoring"
                and not arguments.token
            ):
                raise ManagerError("--token is required to resume this operation")
            if arguments.runner_file:
                supplied = self.packages.select(arguments.runner_file)
                saved_package = operation.get("package")
                if saved_package is None or supplied["sha256"] != saved_package:
                    raise ManagerError("Retry must use the same runner package")
            saved_package = operation.get("package")
            if saved_package:
                resolved_package = self.store.package(saved_package)
                if resolved_package:
                    self.packages.verify(resolved_package)
        if operation["phase"] == "stopping":
            affected = [
                item for item in operation["items"] if item["old_name"] is not None
            ]
            self.tmux.stop(
                name,
                affected,
                operation,
                self.store.save,
                arguments.timeout,
                arguments.force,
            )
            operation["phase"] = "changing"
            self.store.save()
        if operation["phase"] == "changing":
            for item in sorted(
                operation["items"],
                key=lambda value: (value["new_name"] is not None, -value["index"]),
            ):
                self.change_instance(name, group, operation, item, arguments.token)
            group["count"] = operation["final_count"]
            if operation["kind"] in ("create", "update"):
                group["package"] = operation.get("package")
            operation["phase"] = "restoring"
            self.store.save()
        if operation["phase"] == "restoring":
            for instance in self.store.instances(name, group):
                if instance["index"] in operation["resume"]:
                    self.registered(name, instance, group)
                    self.tmux.start(name, instance, group["proxy_command"])
            del group["pending"]
            if not group["count"]:
                del groups[name]
            self.store.save()

    def change_instance(
        self,
        name: str,
        group: Group,
        operation: Operation,
        item: OperationItem,
        token: str | None,
    ) -> None:
        """Advance one runner through its persisted operation stages."""
        if item["stage"] == "done":
            return
        path = Path(item["path"])
        if path.exists():
            assert_no_unmanaged_process(path)
        if item["stage"] == "allocate":
            path.parent.mkdir(parents=True, exist_ok=True)
            if path.exists() or path.is_symlink():
                if path.is_symlink() or not path.is_dir():
                    raise ManagerError(f"Target is not an owned directory: {path}")
                marker = path / ".manager-owner.json"
                if marker.exists():
                    self.owned(name, item)
                elif any(path.iterdir()):
                    raise ManagerError(
                        f"Refusing to claim a nonempty directory: {path}"
                    )
            else:
                path.mkdir()
            atomic_json(
                path / ".manager-owner.json", self.identity(name, item["index"])
            )
            item["stage"] = "installing"
            self.store.save()
        if item["old_name"] == item["new_name"] and item["stage"] == "ready":
            self.registered(name, item, group)
            item["stage"] = "installing"
            self.store.save()
        if item["stage"] == "ready":
            self.registered(name, item, group)
            item["stage"] = "unregistering"
            self.store.save()
        if item["stage"] == "unregistering":
            self.owned(name, item)
            has_runner = (path / ".runner").exists()
            has_credentials = (path / ".credentials").exists()
            if has_runner and has_credentials:
                old_name = item["old_name"]
                assert old_name is not None
                github.unregister(path, old_name, group, token)
            elif has_runner or has_credentials:
                raise ManagerError(
                    f"Partial local unregistration at {path}; inspect config.sh removal before retrying"
                )
            item["stage"] = "unregistered"
            self.store.save()
        if item["stage"] == "unregistered":
            item["stage"] = "moving" if item["new_name"] else "deleting"
            self.store.save()
        if item["stage"] == "deleting":
            if path.exists() or path.is_symlink():
                if path.is_symlink():
                    raise ManagerError(
                        f"Refusing to delete a symlinked runner directory: {path}"
                    )
                if any(path.iterdir()):
                    self.owned(name, item)
                assert_no_unmanaged_process(path)
                for child in path.iterdir():
                    if child.name == ".manager-owner.json":
                        continue
                    if child.is_dir() and not child.is_symlink():
                        shutil.rmtree(child)
                    else:
                        child.unlink()
                (path / ".manager-owner.json").unlink(missing_ok=True)
                path.rmdir()
            item["stage"] = "done"
            self.store.save()
            return
        if item["stage"] == "moving":
            new_name = item["new_name"]
            assert new_name is not None
            destination = Path(group["directory"]) / new_name
            if path.exists():
                self.owned(name, item)
                if destination.exists() or destination.is_symlink():
                    raise ManagerError(f"Rename destination is occupied: {destination}")
                path.rename(destination)
            else:
                moved_instance: Instance = {
                    "index": item["index"],
                    "name": item["name"],
                    "path": str(destination),
                }
                self.owned(name, moved_instance)
            item["path"] = str(destination)
            item["name"] = new_name
            path = destination
            item["stage"] = (
                "installing"
                if operation["kind"] == "create"
                and operation.get("package") != group["package"]
                else "registering"
            )
            self.store.save()
        if item["stage"] == "installing":
            self.owned(name, item)
            package = self.store.package(operation.get("package"))
            assert package is not None
            self.packages.install(package, path)
            item.pop("package", None)
            item["stage"] = "registering"
            self.store.save()
        if item["stage"] == "registering":
            self.owned(name, item)
            new_name = item["new_name"]
            assert new_name is not None
            github.register(path, new_name, group, token)
            item["stage"] = "done"
            self.store.save()
            print(f"Configured {item['name']}", flush=True)

    def control(self, arguments: Arguments, name: str, group: Group) -> dict[str, Any]:
        """Start or stop a group while preserving retry progress."""
        instances = self.store.instances(name, group)
        for instance in instances:
            self.registered(name, instance, group)
        states = [self.tmux.state(name, instance)[0] for instance in instances]
        if not group.get("pending"):
            group["pending"] = {
                "kind": arguments.command,
                "target": None,
                "stop_sent": {},
            }
            self.store.save()
        if arguments.command == "start":
            for instance in instances:
                self.tmux.start(name, instance, group["proxy_command"])
        else:
            self.tmux.stop(
                name,
                instances,
                group["pending"],
                self.store.save,
                arguments.timeout,
                arguments.force,
            )
        del group["pending"]
        self.store.save()
        if arguments.command == "start":
            already = sum(state != "stopped" for state in states)
            return {
                "name": name,
                "started": len(instances) - already,
                "already": already,
                "total": len(instances),
            }
        already = sum(state == "stopped" for state in states)
        return {
            "name": name,
            "stopped": len(instances) - already,
            "already": already,
            "total": len(instances),
        }

    def restart_failure(self, name: str, group: Group) -> dict[str, Any]:
        """Restart only runners currently reported as failure."""
        instances = self.store.instances(name, group)
        failed = 0
        for instance in instances:
            self.registered(name, instance, group)
            state, pane = self.tmux.state(name, instance)
            if self.tmux.failure(pane) or state in ("unknown", "error"):
                failed += 1
                self.tmux.restart(name, instance, group["proxy_command"])
        return {
            "name": name,
            "restarted": failed,
            "already": len(instances) - failed,
            "total": len(instances),
        }

    def import_group(self, arguments: Arguments, groups: Groups) -> int:
        """Adopt existing registered instances after confirming they are stopped."""
        name = arguments.name
        count = arguments.count
        base = arguments.directory
        assert base is not None
        instances: list[Instance] = []
        urls: set[str] = set()
        for index in range(count):
            expected = runner_name(name, self.store.hostname, index, count)
            path = base / expected
            if path.is_symlink() or path.resolve() != path:
                raise ManagerError(f"Cannot import symlinked runner directory: {path}")
            value = metadata(path)
            stored_url = value.get("gitHubUrl") or arguments.url
            if not isinstance(stored_url, str) or not stored_url:
                raise ManagerError(
                    f"Runner metadata has no GitHub URL; provide --url: {path}"
                )
            url = stored_url.rstrip("/")
            if arguments.url and url != arguments.url:
                raise ManagerError(f"Imported URL does not match --url: {path}")
            verify_registration(path, expected, url)
            urls.add(url)
            assert_no_unmanaged_process(path)
            marker = path / ".manager-owner.json"
            if marker.exists() and read_json(marker) != self.identity(name, index):
                raise ManagerError(
                    f"Runner directory already belongs to another group: {path}"
                )
            version_file = path / "bin" / "Runner.Listener"
            if not version_file.is_file() or not (path / "run.sh").is_file():
                raise ManagerError(f"Incomplete runner installation: {path}")
            version = (
                "unresolved"
                if arguments.dry_run
                else execute([str(version_file), "--version"], cwd=path).stdout.strip()
            )
            if not version:
                raise ManagerError(f"Cannot determine imported runner version: {path}")
            instances.append(
                {
                    "index": index,
                    "name": expected,
                    "path": str(path),
                    "package": self.store.remember_import(version, path),
                }
            )
        if len(urls) != 1:
            raise ManagerError("Imported group contains multiple GitHub URLs")
        packages = {instance["package"] for instance in instances}
        if len(packages) != 1:
            raise ManagerError("Imported runners must all use the same package")
        group: Group = {
            "directory": str(base),
            "url": urls.pop(),
            "labels": arguments.labels or [],
            "proxy_command": arguments.proxy_command or [],
            "count": count,
            "package": packages.pop(),
        }
        existing = groups.get(name)
        if existing:
            if existing.get("pending"):
                raise ManagerError("Cannot import a group with an unfinished operation")
            comparable = ("directory", "url", "labels", "proxy_command", "count")
            if any(existing.get(field) != group.get(field) for field in comparable):
                raise ManagerError(
                    "Imported group conflicts with the existing configuration"
                )
            if arguments.dry_run:
                print(f"[DRY RUN] {name} is already imported; no changes")
            return 0
        self.check_paths(name, {**group, "count": 0}, 0, groups)
        for other_name, other in groups.items():
            for other_path in self.reserved_paths(other_name, other):
                if any(
                    Path(item["path"]) == other_path
                    or Path(item["path"]).is_relative_to(other_path)
                    or other_path.is_relative_to(Path(item["path"]))
                    for item in instances
                ):
                    raise ManagerError("Imported directory overlaps another group")
        if arguments.dry_run:
            print(
                f"[DRY RUN] Import {count} stopped runners as {name}; labels: {','.join(group['labels']) or '(none)'}"
            )
            for instance in instances:
                print(
                    f"[DRY RUN] Read runner version and write ownership marker: {instance['path']}"
                )
            print(f"[DRY RUN] Save group {name} to {self.store.path}")
            return
        for instance in instances:
            atomic_json(
                Path(instance["path"]) / ".manager-owner.json",
                self.identity(name, instance["index"]),
            )
        groups[name] = group
        self.store.save()
        return count

    def status(self, selected: str | None = None, verbose: int = 0) -> Status:
        """Collect live status and pending-operation summaries for this host."""
        groups = self.store.load()
        if selected and selected not in groups:
            raise ManagerError(f"Unknown runner group: {selected}")
        self.tmux.begin_observation()
        panes = self.tmux.panes() if groups else {}
        process_table = processes() if groups else {}
        process_directories = runner_directories(process_table) if groups else {}
        result: Status = {"hostname": self.store.hostname, "groups": []}
        for name, group in sorted(groups.items()):
            if selected and name != selected:
                continue
            pending = group.get("pending")
            summary: GroupStatus = {
                "name": name,
                "count": group["count"],
                "pending": None,
                "instances": [],
            }
            if pending:
                summary["pending"] = {
                    "kind": pending["kind"],
                    "target": pending["target"],
                    "phase": pending.get("phase"),
                }
            for instance in self.store.instances(name, group):
                package = self.store.data["packages"].get(instance.get("package", ""))
                row: InstanceStatus = {
                    "index": instance["index"],
                    "name": instance["name"],
                    "directory": instance["path"],
                    "version": package["version"] if package else "unknown",
                    "tmux": None,
                    "state": "unknown",
                }
                pane = None
                if verbose:
                    row["current_task"] = None
                    row["started_at"] = None
                    row["elapsed"] = None
                    row["last_task"] = None
                    row["result"] = None
                try:
                    self.registered(name, instance, group)
                    pane = self.tmux.pane(
                        name, instance["index"], Path(instance["path"]), panes
                    )
                    row["state"], pane = self.tmux.state(
                        name,
                        instance,
                        pane=pane,
                        table=process_table,
                        directories=process_directories,
                    )
                    if pane:
                        row["tmux"] = f"{pane['session']} {pane['id']}"
                    if failure := self.tmux.failure(pane):
                        row["state"] = "error"
                        row["detail"] = failure
                    if verbose:
                        details = self.tmux.details(pane, row["state"])
                        row["current_task"] = details["current_task"]
                        row["started_at"] = details["started_at"]
                        row["elapsed"] = details["elapsed"]
                        row["last_task"] = details["last_task"]
                        row["result"] = details["result"]
                        if row["state"] == "unknown" and details["state"] != "unknown":
                            row["state"] = details["state"]
                except ManagerError as error:
                    row["state"] = "error"
                    row["detail"] = str(error)
                if row["state"] == "unknown":
                    row["detail"] = "Cannot determine runner state from tmux output"
                if verbose >= 3 and row["state"] != "stopped":
                    try:
                        if pane is None:
                            pane = self.tmux.pane(
                                name, instance["index"], Path(instance["path"])
                            )
                            if pane:
                                row["tmux"] = f"{pane['session']} {pane['id']}"
                        row["tail"] = self.tmux.tail(pane)
                    except ManagerError as error:
                        row["tail"] = f"Unavailable: {error}"
                summary["instances"].append(row)
            result["groups"].append(summary)
        return result

    def info(self, selected: str | None = None) -> Status:
        """Collect installation metadata without probing runner processes."""
        groups = self.store.load()
        if selected and selected not in groups:
            raise ManagerError(f"Unknown runner group: {selected}")
        panes = self.tmux.panes() if groups else {}
        result: Status = {"hostname": self.store.hostname, "groups": []}
        for name, group in sorted(groups.items()):
            if selected and name != selected:
                continue
            summary: GroupStatus = {
                "name": name,
                "count": group["count"],
                "pending": None,
                "instances": [],
            }
            pending = group.get("pending")
            if pending:
                summary["pending"] = {
                    "kind": pending["kind"],
                    "target": pending["target"],
                    "phase": pending.get("phase"),
                }
            for instance in self.store.instances(name, group):
                package = self.store.data["packages"].get(instance.get("package", ""))
                row: InstanceStatus = {
                    "index": instance["index"],
                    "name": instance["name"],
                    "directory": instance["path"],
                    "version": package["version"] if package else "unknown",
                    "tmux": None,
                    "state": "unknown",
                }
                pane = self.tmux.pane(
                    name, instance["index"], Path(instance["path"]), panes
                )
                if pane:
                    row["tmux"] = f"{pane['session']} {pane['id']}"
                summary["instances"].append(row)
            result["groups"].append(summary)
        return result
