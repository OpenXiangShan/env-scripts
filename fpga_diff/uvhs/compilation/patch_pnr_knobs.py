#!/usr/bin/env python3
"""Patch generated UVHS PnR scripts between -genScriptOnly and -runOnly."""
from __future__ import annotations

import argparse
import os
import re
from pathlib import Path
from textwrap import dedent, indent

from anchor_manager import anchor_current_dcp, config_tag, detect_vivado_version, validate_anchor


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


def patch_incremental_anchor(txt, path, resolved_dcp, actual_sha, incr_mode, fail_closed_reuse):
    if incr_mode == "auto":
        load = "read_checkpoint -auto_incremental $_fd_incr_dcp"
    else:
        load = f"read_checkpoint -incremental $_fd_incr_dcp -directive {incr_mode}"
    if fail_closed_reuse:
        fallback = 'error {Missing incremental reuse report (Constraints 18-12172 / Vivado_Tcl 4-1062)}'
    else:
        fallback = 'puts {INFO: [FPGA_DIFF_INCR] Vivado auto-incremental fell back to full PnR}'
    # Quote the resolved target, not the mutable current symlink.
    dcp = re.sub(r'([\\$"\[\]{}])', r'\\\1', str(resolved_dcp))
    block = dedent(f'''\
        # FPGA_DIFF_INCR
        set eco_incremental off
        set _fd_incr_dcp "{dcp}"
        puts {{INFO: [FPGA_DIFF_INCR] anchor sha256={actual_sha} mode={incr_mode}}}
        {load}
        set _fd_reuse [file join $bitstream_dir "${{curr_module}}_incr_reuse_pre_place.rpt"]
        set _fd_tmp "${{_fd_reuse}}.[pid].[clock clicks].tmp"
        if {{![catch {{report_incremental_reuse -file $_fd_tmp}}] &&
            [file isfile $_fd_tmp] && [file size $_fd_tmp] > 0}} {{
            file rename -force $_fd_tmp $_fd_reuse
        }} else {{
            file delete -force $_fd_tmp
            {fallback}
        }}
        # END FPGA_DIFF_INCR
        ''')
    pattern = r'^(([ \t]*)uvPnR::uv_power_opt_design\s+"post_opt"[ \t]*\n)'
    return sub_required(txt, path, pattern, lambda m: m[1] + indent(block, m[2]))


def incremental_plan(args, slots):
    version = detect_vivado_version()
    if args.incr_dcp:
        if not args.incr_fpga and len(slots) > 1:
            raise ValueError("multi-FPGA --incr-dcp requires --incr-fpga")
        slot = args.incr_fpga or next(iter(slots))
        if not slot or slot not in slots:
            raise ValueError(f"unknown --incr-fpga {slot!r}, expected one of {sorted(slots)}")
        anchor = validate_anchor(args.incr_dcp, platform=args.platform, slot=slot,
                                 vivado_version=version, require_meta=False)
        return {slot: anchor}, set()
    if not args.incr_cache_dir:
        return {}, set()
    if args.platform == "vp1902":
        print("INFO: skipping native incremental PnR on VP1902 (Rubik)")
        return {}, set()
    if not version:
        print("INFO: skipping automatic incremental PnR (cannot determine Vivado version)")
        return {}, set()

    anchors, seed = {}, set()
    cfg = config_tag(os.getenv("NO_DIFF"), os.getenv("DIFFTEST_HOSTIF") or "XDMA")
    for slot in sorted(slots):
        current = anchor_current_dcp(args.incr_cache_dir, args.design, cfg, args.platform, slot)
        try:
            anchors[slot] = validate_anchor(current, platform=args.platform, slot=slot, vivado_version=version)
        except (OSError, ValueError) as exc:
            seed.add(slot)
            print(f"INFO: {slot}: {exc}; full PnR will seed the cache on golden completion")
    return anchors, seed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pnr-dir", type=Path, required=True)
    parser.add_argument("--max-threads", type=int, choices=range(33), metavar="0..32", default=0)
    parser.add_argument("--bit-threads", type=int, choices=range(33), metavar="0..32", default=0)
    parser.add_argument("--dump-pre-wr-bit", action="store_true")
    parser.add_argument("--skip-util", action="store_true")
    parser.add_argument("--platform", type=str.lower, choices=("vu19p", "vp1902"),
                        default=os.getenv("UVHS_PLATFORM", "vu19p"))
    parser.add_argument("--design", default=os.getenv("CPU", ""))
    parser.add_argument("--incr-cache-dir", default="")
    parser.add_argument("--incr-dcp", default="")
    parser.add_argument("--incr-fpga", type=str.lower, default="")
    parser.add_argument("--incr-mode", default="auto", choices=("auto", "RuntimeOptimized", "TimingClosure", "Quick"))
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    slots = {}
    for strategy in sorted(args.pnr_dir.rglob("strategy.tcl")):
        sd = strategy.parent
        if (sd / "compile.tcl").is_file():
            match = re.search(r"(?:^|/)(B\d+)/(F\d+)/", sd.as_posix(), re.I)
            slots[sd] = f"{match[1]}.{match[2]}".lower() if match else ""
    if not slots:
        parser.error(f"no generated strategies under {args.pnr_dir}")
    anchors, seed = incremental_plan(args, set(slots.values()))
    strict = bool(args.incr_dcp) or args.incr_mode != "auto"

    # Validate every edit before writing. UVHS-2 strategies can share a
    # symlinked Script/compile.tcl, so write each resolved file only once.
    edits = {}

    def plan_edit(path, original, updated):
        path = path.resolve()
        if path in edits and edits[path][1] != updated:
            raise ValueError(f"conflicting slot edits for shared script: {path}")
        edits[path] = original, updated

    for sd, slot in slots.items():
        settings = sd / "globals.tcl" if (sd / "globals.tcl").is_file() else sd / "strategy.tcl"
        original = settings.read_text()
        dump = args.dump_pre_wr_bit or slot in seed
        plan_edit(settings, original, patch_settings_text(original, settings, args.max_threads, dump))

        path = sd / "compile.tcl"
        original = path.read_text()
        # Strip prior injected blocks so disabling knobs restores vendor defaults.
        updated = re.sub(r"(?ms)^# FPGA_DIFF_IMAGE_THREADS\n.*?# END FPGA_DIFF_IMAGE_THREADS\n", "", original)
        updated = re.sub(r"(?ms)^[ \t]*# FPGA_DIFF_INCR\n.*?# END FPGA_DIFF_INCR\n", "", updated)
        if args.bit_threads:
            updated = patch_image_threads(updated, path, args.bit_threads)
        if args.skip_util:
            updated = patch_skip_util(updated)
        if slot in anchors:
            dcp, sha, _ = anchors[slot]
            updated = patch_incremental_anchor(updated, path, dcp, sha, args.incr_mode, strict)
        plan_edit(path, original, updated)

    pending = {path: new for path, (old, new) in edits.items() if old != new}
    if not args.dry_run:
        for path, updated in pending.items():
            path.write_text(updated)
    print(f"PATCH_UVHS_PNR_OK dry_run={args.dry_run} strategies={len(slots)} files_changed={len(pending)}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as exc:
        raise SystemExit(f"ERROR: {exc}") from exc
