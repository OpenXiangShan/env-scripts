#!/usr/bin/env bash
# UVHS fast_sign_off=0 and offline runtime DB verification for RapidWright slots.
# Usage:
#   run_signoff.sh --project-dir <uvhs_work_dir> --work-dir <signoff_dir> \
#     --slot <BOARD>.<FPGA>=<pnr_run_dir> [--slot ...] \
#     [--strategy Strategy_uv_placer_balance_slrs] [--platform U2|V1] \
#     [--threads 8] [--parallel] [--resume-after-extract]

set -euo pipefail
export LC_ALL=C LANG=C

die() {
    echo "ERROR: $1" >&2
    exit "${2:-2}"
}

check_log() {
    grep -Eq 'Total ERROR: +0 ' "$1" && grep -Eq 'Total FATAL: +0 ' "$1" ||
        die "Expected zero errors and fatals in $1" 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
EXTRACT_TCL="$(cd "$SCRIPT_DIR/../tcl" && pwd -P)/extract_signoff.tcl"

PROJECT_DIR=""
WORK_DIR=""
STRATEGY="Strategy_uv_placer_balance_slrs"
PLATFORM="U2"
THREADS=8
PARALLEL=0
RESUME_AFTER_EXTRACT=0
SLOTS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --project-dir) PROJECT_DIR="$2"; shift 2 ;;
        --work-dir)    WORK_DIR="$2"; shift 2 ;;
        --slot)        SLOTS+=("$2"); shift 2 ;;
        --strategy)    STRATEGY="$2"; shift 2 ;;
        --platform)    PLATFORM="$2"; shift 2 ;;
        --threads)     THREADS="$2"; shift 2 ;;
        --parallel)    PARALLEL=1; shift ;;
        --resume-after-extract) RESUME_AFTER_EXTRACT=1; shift ;;
        -h|--help)
            sed -n '2,7p' "$0"
            exit 0
            ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ "$PLATFORM" == U2 || "$PLATFORM" == V1 ]] || die "--platform must be U2 or V1, got '$PLATFORM'"
[[ -n "$PROJECT_DIR" && -n "$WORK_DIR" && ${#SLOTS[@]} -gt 0 ]] ||
    die "--project-dir, --work-dir, and at least one --slot <BOARD>.<FPGA>=<pnr_dir> are required"
[[ -n "${UV_ROOT:-}" && -x "$UV_ROOT/bin/uv_shell" ]] ||
    die "UV_ROOT must point to a valid UVHS installation"
UV_ROOT="$(cd "$UV_ROOT" && pwd -P)"
SIGNOFF_SHELL="$UV_ROOT/bin/uv_shell"
if [[ "$PLATFORM" == V1 ]]; then
    # UVHS-2 still uses uv_shell for tim_worker and rdb_gen.
    SIGNOFF_SHELL="$UV_ROOT/bin/uvhs2_shell"
    [[ -x "$SIGNOFF_SHELL" ]] || die "V1 signoff requires $SIGNOFF_SHELL"
fi

VIVADO_BIN="${VIVADO_BIN:-${RAPIDWRIGHT_VIVADO:-${UV_XILINX_VIVADO:+${UV_XILINX_VIVADO}/bin/vivado}}}"
[[ -n "$VIVADO_BIN" ]] || die "Set VIVADO_BIN, RAPIDWRIGHT_VIVADO, or UV_XILINX_VIVADO"
if [[ "$VIVADO_BIN" == */* ]]; then
    vivado_dir="$(cd "$(dirname "$VIVADO_BIN")" && pwd -P)"
    VIVADO_BIN="$vivado_dir/${VIVADO_BIN##*/}"
else
    VIVADO_BIN="$(command -v "$VIVADO_BIN")" || die "Vivado executable not found on PATH"
fi
[[ -x "$VIVADO_BIN" ]] || die "Vivado executable not found: $VIVADO_BIN"
[[ -d "$PROJECT_DIR/hw.dat" ]] || die "source hw.dat not found under $PROJECT_DIR"

PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd -P)"
PROJECT_HW_DAT="$(cd "$PROJECT_DIR/hw.dat" && pwd -P)"
mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd -P)"

# Mirror uvhs.mk UVHS_TOOL_ENV so uv_shell/make link work with compat wrappers and PATH.
export PATH="$UV_ROOT/bin:$UV_ROOT/lib/venv3.8/bin:$UV_ROOT/lib/gcc10.3/bin:$PATH"
export UVHS_RUNTIME_LIB_DIR="${UVHS_RUNTIME_LIB_DIR:-$WORK_DIR/.uvhs-runtime-lib}"
RUNTIME_DIR="$(cd "$SCRIPT_DIR/../../runtime" && pwd -P)"
if [[ -z "${UVSHELL_EXEC_NAME:-}" && -x "$RUNTIME_DIR/uv_shell_exec_compat.sh" ]]; then
    export UVSHELL_EXEC_NAME="$RUNTIME_DIR/uv_shell_exec_compat.sh"
fi
if [[ -z "${UVHS_COMPAT_BIN:-}" && -d "$PROJECT_DIR/.uvhs-compat-bin" ]]; then
    export UVHS_COMPAT_BIN="$PROJECT_DIR/.uvhs-compat-bin"
fi

SYS="$WORK_DIR/system"
LOGS="$WORK_DIR/logs"

# Compare whole path components. WORK_DIR may be under the project, never under hw.dat.
check_staging() {
    local src
    for src in "$PROJECT_DIR" "$PROJECT_HW_DAT"; do
        [[ "$src/" != "$SYS/"* ]] || die "source path ($src) overlaps staging directory $SYS"
    done
    [[ "$SYS/" != "$PROJECT_HW_DAT/"* ]] || die "staging directory ($SYS) overlaps source $PROJECT_HW_DAT"
}

if [[ "$RESUME_AFTER_EXTRACT" -eq 0 ]]; then
    check_staging
    rm -rf "$SYS"
    mkdir -p "$SYS"
    echo "=== 1. Stage isolated hw.dat into $SYS/hw.dat ==="
    cp -a "$PROJECT_HW_DAT" "$SYS/hw.dat"
fi
mkdir -p "$LOGS"

resolve_slot_paths() {
    local spec="$1"
    SLOT_ID="${spec%%=*}"
    local board="${SLOT_ID%%.*}" fpga="${SLOT_ID#*.}"
    local fdir="$SYS/hw.dat/Compile/PnR/$board/$fpga"
    SLOT_TAG="${board}_${fpga}"
    SLOT_RUN="$fdir/vivado/Rundir/$STRATEGY"
    SLOT_TIMING="$fdir/timing/Task_strategy_0"
}

stage_slot() {
    resolve_slot_paths "$1"
    local pnr_dir f
    pnr_dir="$(cd "${1#*=}" && pwd -P)"
    [[ -d "$SLOT_RUN" && -d "$SLOT_TIMING" ]] || die "UVHS slot directory missing for $SLOT_ID: $SLOT_RUN" 1

    mkdir -p "$SLOT_RUN/bitstream/timing" "$SLOT_RUN/Log"
    rm -f "$SLOT_TIMING/.reuse_extract.ok" "$SLOT_TIMING/.signoff.vivado.finish"
    local files=(pnr_routed.dcp pnr.bit pnr.bin pnr.loc pnr.ll pnr_io.txt)
    if [[ "$PLATFORM" == V1 ]]; then
        files=(pnr_routed.dcp pnr.pdi pnr.loc pnr.ll.gz pnr_io.txt)
        rm -f "$SLOT_RUN/bitstream/"{pnr.bit,pnr.bin,pnr.ll,pnr.bit.hash,pnr.bin.hash}
    fi
    for f in "${files[@]}"; do
        test -s "$pnr_dir/bitstream/$f"
        cp -p "$pnr_dir/bitstream/$f" "$SLOT_RUN/bitstream/$f"
    done
    if [[ -f "$pnr_dir/vivado.log" ]]; then
        cp -p "$pnr_dir/vivado.log" "$SLOT_RUN/Log/pnr_vivado.log"
    fi
    if [[ "$PLATFORM" == V1 ]]; then
        (cd "$SLOT_RUN" && sha256sum bitstream/pnr.pdi > bitstream/pnr.pdi.hash)
    else
        (cd "$SLOT_RUN/bitstream" && sha256sum pnr.bit > pnr.bit.hash && sha256sum pnr.bin > pnr.bin.hash)
    fi

    python3 - "$SLOT_RUN" "$SLOT_TIMING" <<'PY'
import sys
from pathlib import Path

run, tdir = map(Path, sys.argv[1:])
strat = (run / "strategy.tcl").read_text()
if "source compile.tcl" not in strat:
    raise SystemExit(f"'source compile.tcl' not found in {run}/strategy.tcl")
(run / "setup.tcl").write_text(strat.split("source compile.tcl", 1)[0])

ts_path = run / "timing_signoff.tcl"
ts = ts_path.read_text()
if "set fast_sign_off 1" in ts:
    ts_path.write_text(ts.replace("set fast_sign_off 1", "set fast_sign_off 0"))
elif "set fast_sign_off 0" not in ts:
    raise SystemExit(f"fast_sign_off setting not found in {ts_path}")

sw_path = tdir / "signoff_worker.tcl"
sw = sw_path.read_text()
sw_path.write_text(sw.replace("set cleanup_so_files_mode remove", "set cleanup_so_files_mode keep"))
PY
    echo "STAGED_SLOT $SLOT_ID <- $pnr_dir"
}

run_slot_signoff() {
    resolve_slot_paths "$1"
    local q
    if [[ "$RESUME_AFTER_EXTRACT" -eq 0 ]]; then
        rm -f "$SLOT_TIMING/.reuse_extract.ok"
        (
            cd "$SLOT_RUN"
            "$VIVADO_BIN" -mode batch -nojournal -log "$LOGS/${SLOT_TAG}_extract.log" \
                -source "$EXTRACT_TCL" -tclargs "$THREADS" \
                </dev/null >"$LOGS/${SLOT_TAG}_extract.console" 2>&1
        )
        grep -Fq 'EXTRACT_SIGNOFF_OK' "$LOGS/${SLOT_TAG}_extract.log"
        touch "$SLOT_TIMING/.reuse_extract.ok"
    fi
    test -f "$SLOT_TIMING/.reuse_extract.ok"
    test -f "$SLOT_TIMING/.signoff.vivado.finish"
    test ! -e "$SLOT_TIMING/.fast_sign_off"

    (
        cd "$SLOT_TIMING"
        bash "$UV_ROOT/bin/uv_shell" -no_init -type tim_worker -script signoff_worker.tcl \
            </dev/null >"$LOGS/${SLOT_TAG}_worker.log" 2>&1
        test -f "$SLOT_TIMING/.signoff_worker.finish"
        test -s "$SLOT_TIMING/soresult.dat"
        check_log "$LOGS/${SLOT_TAG}_worker.log"
    )

    (
        cd "$SLOT_RUN"
        bash "$UV_ROOT/bin/uv_shell" -type rdb_gen -pre_script pre_genRtdb.tcl -script genRtdb.tcl \
            </dev/null >"$LOGS/${SLOT_TAG}_genRtdb.log" 2>&1
        test -f rtdb.done
        for q in coord fpga.dat fv.dat; do
            test -s "uvrtdb/$q"
        done
        check_log "$LOGS/${SLOT_TAG}_genRtdb.log"
        make SHELL=/bin/bash link >"$LOGS/${SLOT_TAG}_link.log" 2>&1
    )
    echo "SIGNOFF_SLOT_OK $SLOT_ID"
}

if [[ "$RESUME_AFTER_EXTRACT" -eq 0 ]]; then
    for spec in "${SLOTS[@]}"; do
        stage_slot "$spec"
    done
fi

echo "=== 2. Run per-slot fast_sign_off=0 extraction, tim_worker, and genRtdb ==="
if [[ "$PARALLEL" -eq 1 && ${#SLOTS[@]} -gt 1 ]]; then
    pids=()
    for spec in "${SLOTS[@]}"; do
        run_slot_signoff "$spec" &
        pids+=("$!")
    done
    rc=0
    for pid in "${pids[@]}"; do
        wait "$pid" || rc=1
    done
    (( rc == 0 )) || exit "$rc"
else
    for spec in "${SLOTS[@]}"; do
        run_slot_signoff "$spec"
    done
fi

echo "=== 3. Reopen UV_INCR_SO_DB, report system performance, and commit runtime data ==="
cat > "$WORK_DIR/reopen_signoff.tcl" <<'TCL'
open_checkpoint UV_INCR_SO_DB -stage -workspace hw.dat
puts SIGNOFF_PERF_BEGIN
report_system_performance -show_clock_relation -verbose
puts SIGNOFF_PERF_END
puts SIGNOFF_PATHS_BEGIN
report_path -max_path 100
puts SIGNOFF_PATHS_END
if {![file exists hw.dat/Compile/Timing/fmax_post_implementation.log]} {
    error "Missing hw.dat/Compile/Timing/fmax_post_implementation.log"
}
commit_runtime_data
puts SIGNOFF_SYSTEM_COMMITTED
exit
TCL

(
    cd "$SYS"
    bash "$SIGNOFF_SHELL" -bypass_vivado_version_check -s "$WORK_DIR/reopen_signoff.tcl" \
        </dev/null >"$LOGS/reopen.log" 2>&1
    check_log "$LOGS/reopen.log"
    grep -Fq 'SIGNOFF_SYSTEM_COMMITTED' "$LOGS/reopen.log"
)

echo "=== 4. Offline runtime load_db and query verification ==="
cat > "$WORK_DIR/query_offline.tcl" <<'TCL'
load_db -db $::env(UVHS_SIGNOFF_DB)
puts "=== QUERY CLOCK DEFAULT ==="
query -clock -default
puts "=== QUERY FPGAS PATH ==="
query -fpgas -path
puts "=== QUERY DDR ==="
query -ddr
exit
TCL

mkdir -p "$WORK_DIR/offline_work"
if [[ "$PLATFORM" == V1 ]]; then
    offline_args=(-t runtime -device "$PLATFORM" -offline -batch -work)
else
    offline_args=(-rt_shell -d "$PLATFORM" -offline -workdir)
fi
UVHS_SIGNOFF_DB="$SYS/hw.dat" bash "$SIGNOFF_SHELL" "${offline_args[@]}" \
    "$WORK_DIR/offline_work" -s "$WORK_DIR/query_offline.tcl" \
    </dev/null >"$LOGS/query.log" 2>&1
check_log "$LOGS/query.log"
grep -Fq 'load db success' "$LOGS/query.log"

echo "SIGNOFF_ALL_PASS db=$SYS/hw.dat"
