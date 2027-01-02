#!/usr/bin/env python3
"""Fetch and verify pinned upstream RapidWright assets outside git."""

import argparse
import hashlib
import os
import subprocess
import sys
import zipfile
from pathlib import Path

RELEASE_TAG = "v2026.2.0-beta"
RELEASE_URL = f"https://github.com/Xilinx/RapidWright/releases/download/{RELEASE_TAG}"
ASSETS = {
    "jar": ("rapidwright-2026.2.0-standalone-lin64.jar", 118441627,
            "55271474c65c2dcfe25e7d77f4fe87b71078eaf2a07056bd787d6b6cccc4c5ce"),
    "data": ("rapidwright_data.zip", 1975057312,
             "5fc3ab1c08bc17ed91043dba59dff3133049e2f9195aa963a6ee96d0ac9caf91"),
}


def verified(path: Path, size: int, sha256: str) -> bool:
    if not path.is_file() or path.stat().st_size != size:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest() == sha256


def fetch_asset(dest: Path, key: str, verify_only: bool) -> Path:
    name, size, sha256 = ASSETS[key]
    target = dest / name
    if verified(target, size, sha256):
        return target
    if verify_only:
        raise SystemExit(f"ERROR: RapidWright asset missing or size/SHA-256 mismatch: {target}")

    dest.mkdir(parents=True, exist_ok=True)
    part = dest / (name + ".part")
    url = f"{RELEASE_URL}/{name}"
    print(f"Downloading {url} -> {target}", file=sys.stderr)
    try:
        subprocess.run([
            "curl", "--fail", "--location", "--proto", "=https",
            "--connect-timeout", "15", "--max-time", "900", "-o", part, url,
        ], check=True)
        if not verified(part, size, sha256):
            raise SystemExit(f"ERROR: size or SHA-256 mismatch for {name}")
        part.rename(target)
    finally:
        part.unlink(missing_ok=True)
    return target


def main() -> None:
    cache = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    default = os.environ.get("RAPIDWRIGHT_PATH") or cache / "rapidwright" / RELEASE_TAG
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dest", type=Path, default=default, help="Cache directory outside git")
    parser.add_argument("--with-data", action="store_true", help="Fetch and extract device data")
    parser.add_argument("--verify-only", action="store_true", help="Check cache without downloading")
    args = parser.parse_args()

    dest = args.dest.expanduser().resolve()
    jar = fetch_asset(dest, "jar", args.verify_only)
    if args.with_data:
        data = fetch_asset(dest, "data", args.verify_only)
        if not (dest / "data").is_dir():
            print(f"Extracting {data} -> {dest}", file=sys.stderr)
            with zipfile.ZipFile(data) as archive:
                archive.extractall(dest)

    print(f"RAPIDWRIGHT_PATH={dest}")
    print(f"RAPIDWRIGHT_JAR={jar}")


if __name__ == "__main__":
    main()
