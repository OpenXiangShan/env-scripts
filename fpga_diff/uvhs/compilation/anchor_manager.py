#!/usr/bin/env python3
"""Validate and publish immutable per-slot incremental PnR checkpoints."""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import shutil
from datetime import datetime
from pathlib import Path


def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as src:
        for chunk in iter(lambda: src.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def detect_vivado_version(vivado_dir=""):
    raw = vivado_dir or os.getenv("UV_XILINX_VIVADO", "")
    candidates = [raw]
    if raw:
        try:
            resolved = Path(raw).resolve().as_posix()
            if resolved != raw:
                candidates.append(resolved)
        except OSError:
            pass
    for candidate in candidates:
        match = re.search(r"/(20\d{2}\.\d+(?:\.\d+)?)(?:/|$)", candidate)
        if match:
            return match[1]
    return ""


def config_tag(no_diff, hostif):
    return "nodiff" if no_diff == "1" else hostif.lower()


def anchor_current_dcp(cache_dir, design, cfg_tag, platform, slot):
    if not design or design in {".", ".."} or "/" in design or not re.fullmatch(r"b\d+\.f\d+", slot):
        raise ValueError(f"invalid design or slot: {design!r}, {slot!r}")
    return Path(cache_dir) / design / cfg_tag / platform / slot / "current/pre_wr_bit.dcp"


def check_golden(wns, whs, errors):
    for key, value in (("WNS", wns), ("WHS", whs)):
        if type(value) not in (float, int) or not math.isfinite(value) or value < 0:
            raise ValueError(f"invalid {key}: {value}")
    if type(errors) is not int or errors != 0:
        raise ValueError(f"DRC errors: {errors}")


def validate_anchor(dcp_path, *, platform="", slot="", vivado_version="", require_meta=True):
    dcp = Path(dcp_path).resolve()
    path = dcp.with_name("anchor.json")
    try:
        if not dcp.is_file() or not dcp.stat().st_size:
            raise ValueError(f"missing or empty DCP: {dcp}")
        sha = sha256_file(dcp)
        if not require_meta and not path.exists():
            return dcp, sha, None
        meta = json.loads(path.read_text())
    except OSError as exc:
        raise ValueError(str(exc)) from exc
    if not isinstance(meta, dict):
        raise ValueError(f"expected JSON object in {path}")
    for key, expected in (("dcp_sha256", sha), ("platform", platform),
                          ("chip", slot), ("vivado_version", vivado_version)):
        value = meta.get(key)
        if not isinstance(value, str) or not value.strip() or (expected and value != expected):
            raise ValueError(f"invalid or mismatched {key} in {path}")
    check_golden(meta.get("wns_ns"), meta.get("whs_ns"), meta.get("drc_errors"))
    return dcp, sha, meta


def promote(current, src, tag, version, wns, whs, errors, git_commit=""):
    check_golden(wns, whs, errors)
    if not src.is_file() or not src.stat().st_size or not version.strip() or not tag or "/" in tag:
        raise ValueError("expected a nonempty DCP, Vivado version and tag")
    base = current.parent.parent
    design, cfg, platform, slot = base.parts[-4:]
    dest = base / f"{datetime.now():%Y%m%d_%H%M%S}_{tag}"
    dest.mkdir(parents=True)
    dcp = dest / current.name
    shutil.copyfile(src, dcp)
    meta = dict(design=design, config_tag=cfg, platform=platform, chip=slot,
                vivado_version=version, git_commit=git_commit, dcp_sha256=sha256_file(dcp),
                wns_ns=wns, whs_ns=whs, drc_errors=errors)
    manifest = dest / "anchor.json"
    manifest.write_text(json.dumps(meta, indent=2) + "\n")
    for path in (dcp, manifest, dest):
        path.chmod(path.stat().st_mode & ~0o222)
    link = base / f".current.{os.getpid()}"
    if link.exists() or link.is_symlink():
        link.unlink()
    link.symlink_to(dest.name)
    link.replace(current.parent)
    print(json.dumps({"promoted": str(dest), **meta}))


def read_reports(bit):
    timing = (bit / "pnr_timing_summary.rpt").read_text()
    version = re.search(r"Vivado\s+v\.?(\d{4}\.\d+(?:\.\d+)?)", timing)
    row = re.search(r"WNS\(ns\).*\n[ \t]*--[ \t-]*\n([^\n]+)", timing)
    if not version or not row or len(row[1].split()) < 5:
        raise ValueError("missing Vivado version or timing summary")
    cols = row[1].split()
    drc = (bit / "pnr_drc_bitchk.rpt").read_text()
    _, marker, summary = drc.rpartition("1. REPORT SUMMARY")
    table = summary.partition("2. REPORT DETAILS")[0]
    if not marker:
        raise ValueError("missing DRC summary")
    if re.search(r"Checks found:\s*0\b", table):
        errors = 0
    else:
        rows = ([v.strip() for v in line.split("|")] for line in table.splitlines() if "|" in line)
        header = next((r for r in rows if "Severity" in r and "Checks" in r), None)
        if not header:
            raise ValueError("missing DRC summary table")
        severity, checks = header.index("Severity"), header.index("Checks")
        errors = sum(int(r[checks]) for r in rows if len(r) > max(severity, checks) and r[severity] == "Error")
    route = bit / "pnr_route_status.rpt"
    if route.is_file():
        pattern = r"# of (routable nets|fully routed nets|nets with routing errors)[ .:\t]+([\d,]+)"
        counts = {k: int(v.replace(",", "")) for k, v in re.findall(pattern, route.read_text())}
        if (len(counts) != 3 or counts["routable nets"] != counts["fully routed nets"]
                or counts["nets with routing errors"]):
            raise ValueError("incomplete routing or routing errors")
    return version[1], float(cols[0]), float(cols[4]), errors


def auto_promote(args):
    if args.platform == "vp1902":
        print("INFO: skipping native incremental cache on VP1902")
        return
    if not args.vivado_version:
        print("INFO: skipping incremental cache update (cannot determine Vivado version)")
        return
    for fpga in sorted(args.pnr_dir.glob("B[0-9]*/F[0-9]*")):
        slot = f"{fpga.parent.name}.{fpga.name}".lower()
        try:
            current = anchor_current_dcp(args.cache_dir, args.design, args.config_tag, args.platform, slot)
            try:
                validate_anchor(current, platform=args.platform, slot=slot, vivado_version=args.vivado_version)
                print(f"INFO: {slot}: keeping valid golden anchor")
                continue
            except ValueError:
                pass
            marker = fpga / ".strategy"
            lines = [line.strip() for line in marker.read_text().splitlines() if line.strip()] if marker.is_file() else []
            raw_winner = lines[1] if len(lines) >= 2 else (lines[0] if lines else "")
            winner = raw_winner if raw_winner.startswith("Strategy_") else (f"Strategy_{raw_winner}" if raw_winner else "")
            candidates = sorted(fpga.glob("vivado/Rundir/*/bitstream/pnr_pre_wr_bit.dcp"))
            if not candidates:
                raise ValueError("no pre-write checkpoint")
            src = next((p for p in candidates if p.parent.parent.name == winner), candidates[0])
            version, wns, whs, errors = read_reports(src.parent)
            if args.vivado_version and version != args.vivado_version:
                raise ValueError(f"Vivado version mismatch: {version}")
            promote(current, src, "auto", version, wns, whs, errors)
        except (OSError, ValueError, IndexError) as exc:
            print(f"INFO: {slot}: skipping promotion: {exc}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    manual = sub.add_parser("promote")
    auto = sub.add_parser("auto-promote")
    for p in (manual, auto):
        p.add_argument("--cache-dir", type=Path, required=True)
        p.add_argument("--design", required=True)
        p.add_argument("--platform", type=str.lower, choices=("vu19p", "vp1902"), required=True)
        p.add_argument("--config-tag", choices=("xdma", "gbus", "nodiff"), required=p is manual,
                       default=config_tag(os.getenv("NO_DIFF"), os.getenv("DIFFTEST_HOSTIF") or "XDMA"))
        p.add_argument("--vivado-version", required=p is manual, default=detect_vivado_version())
    auto.add_argument("--pnr-dir", type=Path, required=True)
    for name, kind in (("chip", str.lower), ("tag", str), ("dcp", Path),
                       ("wns", float), ("whs", float), ("drc-errors", int)):
        manual.add_argument(f"--{name}", type=kind, required=True)
    manual.add_argument("--git-commit", default="")
    args = parser.parse_args()
    if args.command == "auto-promote":
        auto_promote(args)
    else:
        try:
            current = anchor_current_dcp(args.cache_dir, args.design, args.config_tag, args.platform, args.chip)
            promote(current, args.dcp, args.tag, args.vivado_version, args.wns, args.whs, args.drc_errors, args.git_commit)
        except (OSError, ValueError) as exc:
            parser.error(str(exc))
