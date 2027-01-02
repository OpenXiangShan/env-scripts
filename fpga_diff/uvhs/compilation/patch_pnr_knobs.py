#!/usr/bin/env python3
"""Patch generated UVHS PnR scripts between -genScriptOnly and -runOnly."""
from __future__ import annotations

import argparse
import re
from pathlib import Path
from textwrap import dedent


def sub_required(txt, path, pattern, replacement):
    result, count = re.subn(pattern, replacement, txt, flags=re.M)
    if not count:
        raise ValueError(f"expected {pattern!r} in {path}")
    return result


def patch_settings_text(txt, path, max_threads, dump_pre_wr_bit):
    settings = {}
    if max_threads:
        settings["vivadoMaxThread"] = max_threads
    if dump_pre_wr_bit:
        settings.update(dcp_dump=320, rpt_dump=192)
    for key, value in settings.items():
        txt = sub_required(txt, path, rf"^([ \t]*set\s+{key}\s+)\d+\b", rf"\g<1>{value}")
    return txt


def patch_image_threads(txt, path, threads):
    # The vendor script caps image writing at two threads. Restore its setting
    # even when the original command fails, leaving DRC and signoff alone.
    wrapper = dedent("""\
        # FPGA_DIFF_IMAGE_THREADS
        foreach _fd_cmd {::write_bitstream ::write_device_image} {
            set _fd_orig ${_fd_cmd}_fpga_diff_orig
            if {[llength [info commands $_fd_cmd]] && ![llength [info commands $_fd_orig]]} {
                rename $_fd_cmd $_fd_orig
                proc $_fd_cmd {args} [string map [list @orig@ $_fd_orig] {
                    set previous [get_param general.maxThreads]
                    set_param general.maxThreads @threads@
                    catch {uplevel 1 [list @orig@ {*}$args]} result opts
                    set_param general.maxThreads $previous
                    return -options $opts $result
                }]
            }
        }
        # END FPGA_DIFF_IMAGE_THREADS
        """).replace("@threads@", str(threads))
    pattern = r"^([ \t]*set_part\s+\$xilinx_arch[ \t]*\n)"
    return sub_required(txt, path, pattern, lambda m: m[1] + wrapper)


def patch_skip_util(txt):
    return re.sub(
        r"^([ \t]*)report_utilization\s+-packthru\s+-file\s+\$bitstream_dir/\$\{curr_module\}_utilization\.rpt",
        r'\1puts {INFO: [UVHS_PNR_SKIP_UTIL] skipping report_utilization -packthru}',
        txt, flags=re.M,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pnr-dir", type=Path, required=True)
    parser.add_argument("--max-threads", type=int, choices=range(33), metavar="0..32", default=0)
    parser.add_argument("--bit-threads", type=int, choices=range(33), metavar="0..32", default=0)
    parser.add_argument("--dump-pre-wr-bit", action="store_true")
    parser.add_argument("--skip-util", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    sdirs = sorted(p.parent for p in args.pnr_dir.rglob("strategy.tcl")
                   if (p.parent / "compile.tcl").is_file())
    if not sdirs:
        parser.error(f"no generated strategies under {args.pnr_dir}")

    # Validate every edit before writing. UVHS-2 strategies can share a
    # symlinked Script/compile.tcl, so write each resolved file only once.
    pending = {}
    for sd in sdirs:
        settings = sd / "globals.tcl" if (sd / "globals.tcl").is_file() else sd / "strategy.tcl"
        original = settings.read_text()
        updated = patch_settings_text(original, settings, args.max_threads, args.dump_pre_wr_bit)
        if updated != original:
            pending[settings.resolve()] = updated

        path = (sd / "compile.tcl").resolve()
        original = path.read_text()
        # Strip any prior image-thread wrapper so setting bit_threads=0 restores vendor defaults.
        updated = re.sub(r"(?ms)^# FPGA_DIFF_IMAGE_THREADS\n.*?# END FPGA_DIFF_IMAGE_THREADS\n", "", original)
        if args.bit_threads:
            updated = patch_image_threads(updated, path, args.bit_threads)
        if args.skip_util:
            updated = patch_skip_util(updated)
        if updated != original:
            pending[path] = updated

    if not args.dry_run:
        for path, updated in pending.items():
            path.write_text(updated)
    print(f"PATCH_UVHS_PNR_OK dry_run={args.dry_run} strategies={len(sdirs)} files_changed={len(pending)}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as exc:
        raise SystemExit(f"ERROR: {exc}") from exc
