#!/usr/bin/env python3
"""Plan or run multi-core RapidWright reuse after uvhs_project."""
import argparse
import json
import math
import os
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import ooc_cache as ooc
from ooc_cache import detect_vivado_version

ROOT = Path(__file__).resolve().parents[1]


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=['plan', 'run'])
    p.add_argument('--mode', choices=['off', 'auto', 'on'], default='auto')
    p.add_argument('--platform', choices=['vu19p', 'vp1902'], required=True)
    p.add_argument('--signoff-platform', choices=['U2', 'V1'])
    p.add_argument('--parallel', choices=['0', '1'], default='0')
    for name in ('fpga-diff-dir', 'work-dir', 'filelist', 'rapidwright-home'):
        p.add_argument('--' + name, type=lambda s: Path(s).absolute(), required=True)
    for name in ('cache-dir', 'jar'):
        p.add_argument('--' + name, type=lambda s: Path(s).absolute() if s else None, required=True)
    for name in ('cpu', 'keep-fpgas', 'part', 'core-module', 'config', 'ooc-pblocks', 'ooc-constraints',
                 'ooc-contain-routing', 'ooc-allow-internal-bufg', 'ooc-hold-uncertainty', 'init-patches',
                 'extra-blackboxes', 'incr-dcp', 'pnr-fpgas'):
        p.add_argument('--' + name, default='')
    for name, default in [('make', 'make'), ('java', 'java'), ('java-xmx', '16g'), ('vivado', 'vivado'),
                          ('threads', '8'), ('strategy', 'Strategy_uv_placer_balance_slrs'), ('pnr-gen-only', '0'),
                          ('incr-mode', 'auto'), ('slot-contain-routing', '0'), ('holdfix-iters', '3'),
                          ('allow-unprobed-deltas', '0')]:
        p.add_argument('--' + name, default=default)
    args = p.parse_args(argv)
    device = ooc.PRESETS['platforms'][args.platform]
    args.part = args.part or device['part']
    args.signoff_platform = args.signoff_platform or device['signoff_platform']
    return args


def plan_reuse(args):
    plan = dict(decision='fallback', reason='', core_module='', instance_count=0, source_pblocks=[],
                cache_key='', cache_hit=False)
    if args.mode == 'off':
        return dict(plan, reason='UVHS_RAPIDWRIGHT=off')
    try:
        for name, conflict in [('UVHS_PNR_GEN_ONLY', args.pnr_gen_only == '1'),
                               ('UVHS_PNR_INCR_DCP', args.incr_dcp),
                               ('UVHS_PNR_INCR_MODE', args.incr_mode != 'auto'),
                               ('UVHS_PNR_FPGAS', args.pnr_fpgas)]:
            if conflict:
                raise ValueError(f'{name} conflicts with automatic reuse')
        config = json.loads(Path(args.config).read_text()) if args.config else {}
        plan.update(ooc.detect_multicore(args.filelist, args.cpu, args.platform, args.core_module, config))
        if not plan['eligible']:
            raise ValueError(plan['reason'])
        core = plan['core_module']
        if any(bb.startswith(core + '=') for bb in args.extra_blackboxes.split()):
            raise ValueError(f'UVHS_EXTRA_BLACKBOXES already defines {core}')
        if not shutil.which(args.java):
            raise ValueError(f'Java executable not found: {args.java}')
        java = subprocess.run([args.java, '-version'], check=True, capture_output=True, text=True)
        major = re.search(r'version "(?:1\.)?(\d+)', java.stderr + java.stdout)
        if not major or int(major[1]) < 17:
            raise ValueError('RapidWright requires Java 17 or newer')
        if not args.cache_dir:
            raise ValueError('RAPIDWRIGHT_OOC_CACHE_DIR is empty')
        if not args.jar or not args.jar.is_file() or not args.jar.stat().st_size:
            raise ValueError(f'missing or empty RapidWright JAR: {args.jar}')
        vivado_bin = shutil.which(args.vivado)
        if not vivado_bin:
            raise ValueError(f'Vivado executable not found: {args.vivado}')
        vivado_bin = os.path.abspath(vivado_bin)
        version = detect_vivado_version(vivado_bin)
        if not version:
            raise ValueError(f'cannot determine Vivado version: {vivado_bin}')

        base = Path(args.config).absolute().parent if args.config else Path.cwd()
        custom = base / config['core_filelist'] if config.get('core_filelist') else None
        defines, incdirs, files, headers = ooc.resolve_core_closure(
            custom or args.filelist, core, all_sources=bool(custom))
        count = max(1, math.ceil(plan['instance_count'] / max(1, len(args.keep_fpgas.split()))))
        blocks = ooc.select_source_pblocks(args.cpu, args.platform, count, config, args.ooc_pblocks.split())
        preset = ooc.cpu_preset(args.cpu)
        device = preset.get(args.platform, {})
        contain = int(args.ooc_contain_routing or config.get('ooc_contain_routing', device.get('contain_routing', 1)))
        bufg = int(args.ooc_allow_internal_bufg or config.get('ooc_allow_internal_bufg', device.get('allow_internal_bufg', 0)))
        hold = float(args.ooc_hold_uncertainty or config.get('ooc_hold_uncertainty', preset.get('ooc_hold_uncertainty', 0)))
        paths = config.get('ooc_constraints', device.get('constraints', []))
        constraints = [Path(p).absolute() for p in args.ooc_constraints.split()] or [base / p for p in paths]
        key = ooc.compute_cache_key(core, args.part, version, blocks, contain, bufg, hold, defines,
                                    [ooc.sha256_file(p) for p in constraints], files, headers,
                                    rapidwright_id=ooc.sha256_file(args.jar))
        cache = (args.cache_dir, core, args.platform, key, args.part, version)
        hit = ooc.lookup_ooc(*cache)
        args.vivado = vivado_bin
        plan.update(decision='reuse', config=config, source_pblocks=blocks, cache_key=key, cache_hit=bool(hit),
                    cache=cache, hit=hit, custom=custom, rtl=(defines, incdirs, files), constraints=constraints,
                    contain=contain, bufg=bufg, hold=hold)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        if args.mode == 'on':
            raise ValueError(str(exc)) from exc
        plan['reason'] = str(exc)
    return plan


def _run(*cmd, cwd=None, **env):
    subprocess.run(list(map(str, cmd)), cwd=cwd, env={**os.environ, **env}, check=True)


def _make(args, target, *overrides):
    # The private frontend target does not match the top-level Makefile's uvhs% rule.
    _run(args.make, '-C', args.fpga_diff_dir, target, 'FPGA_BACKEND=uvhs', *overrides)


def _run_native(args, clear_hw_dat=False):
    frontend, backend = [], []
    if clear_hw_dat:
        (args.work_dir / 'backend_run.log').unlink(missing_ok=True)
        shutil.rmtree(args.work_dir / 'hw.dat')
        frontend = [f'UVHS_EXTRA_BLACKBOXES={args.extra_blackboxes}']
        backend = ['UVHS_PNR_GEN_ONLY=0']
    _make(args, '_uvhs_frontend_run', *frontend)
    _make(args, 'uvhs_backend', *backend)


def _vivado(args, script, out, *options):
    out.mkdir(parents=True, exist_ok=True)
    _run(args.vivado, '-mode', 'batch', '-nojournal', '-log', out / 'vivado.log', '-source',
         ROOT / 'tcl' / script, '-tclargs', *options, '--part', args.part, '--threads', args.threads, cwd=out)


def _java(args, tool, *options):
    _run(args.java, '-Xmx' + args.java_xmx, '-cp', args.jar, ROOT / 'java' / f'{tool}.java',
         *options, RAPIDWRIGHT_PATH=str(args.rapidwright_home))


def _core(args, plan, out):
    if plan['hit']:
        entry, meta = plan['hit']
        print(f'INFO: [UVHS_RAPIDWRIGHT] OOC cache hit: {entry}', flush=True)
        return entry, meta['reloc_candidates']
    out.mkdir(parents=True, exist_ok=True)
    filelist = plan['custom'] or out / 'core.f'
    if not plan['custom']:
        ooc.write_core_filelist(filelist, *plan['rtl'])
    _vivado(args, 'ooc_core.tcl', out, '--filelist', filelist, '--top', plan['core_module'], '--out-dir', out,
            '--contain-routing', plan['contain'], '--allow-internal-bufg', plan['bufg'], '--hold-uncertainty', plan['hold'],
            *[arg for pb in plan['source_pblocks'] for arg in ('--pblock', pb)],
            *[arg for cf in plan['constraints'] for arg in ('--constraints', cf)])
    report = out / 'reloc.tsv'
    _java(args, 'RelocateStitch', '--check-reloc', '--core-dcp', out / 'core.dcp', '--core-edf', out / 'core.edf',
          '--report', report)
    candidates = ooc.parse_reloc_report(report)
    return ooc.publish_ooc(*plan['cache'], out, candidates), candidates


def _discover(args, root, core):
    slots, sockets = {}, {}
    for path in sorted((args.work_dir / 'hw.dat/Compile/PnR').glob('B[0-9]*/F[0-9]*')):
        slot = f'{path.parent.name}.{path.name}'
        setup = (path / 'before_link.tcl').read_text()
        fields = dict(re.findall(r'^\s*set\s+(::TOP_MOD|DESIGN_FILE)\s+["{]?([^\s"}]+)', setup, re.M))
        top = fields['::TOP_MOD']
        edif = path / fields['DESIGN_FILE'].replace('$FILE_DIR', str(path))
        shell = root / 'shells' / slot.replace('.', '_')
        _vivado(args, 'canonical_shell.tcl', shell, '--edif', edif, '--top', top, '--out-dir', shell,
                '--discover-module', core)
        slots[slot] = path, top, shell
        sockets[slot] = (shell / 'sockets.txt').read_text().splitlines()
    return slots, sockets


def _run_slot(args, slot, info, placement, work, core, entry, patches):
    path, top, shell = info
    if placement['mode'] == 'native':
        run = path / 'vivado/Rundir' / args.strategy
        (run / 'Log').mkdir(exist_ok=True)
        _run(args.vivado, '-mode', 'batch', '-nojournal', '-log', run / 'Log/pnr_vivado.log',
             '-source', 'strategy.tcl', cwd=run)
        routed = run / 'bitstream/pnr_routed.dcp'
        pre_bit = run / 'bitstream/pnr_pre_wr_bit.dcp'
        if not routed.is_file() or not routed.stat().st_size:
            if not pre_bit.is_file() or not pre_bit.stat().st_size:
                raise ValueError(f'{slot}: native strategy missing routed DCP ({pre_bit})')
            shutil.copyfile(pre_bit, routed)
        return run
    work.mkdir(parents=True, exist_ok=True)
    stitched, manifest, run = work / 'stitched.dcp', work / 'manifest.tsv', work / 'pnr'
    stitch = ['--shell-dcp', shell / 'shell.dcp', '--core-dcp', entry / 'core.dcp', '--core-edf', entry / 'core.edf']
    if (shell / 'shell.edf').is_file():
        stitch.extend(['--shell-edf', shell / 'shell.edf'])
    cores = []
    for c in placement['placements']:
        socket = c['socket']
        stitch.extend(['--inst', f"{socket}:{c['target']}"])
        cores.extend(['--core', f"{socket}={c['pblock']}"])
        for patch in patches:
            if patch.startswith(socket + '/'):
                stitch.extend(['--init-patch', patch])
    _java(args, 'RelocateStitch', *stitch, '--out-dcp', stitched, '--manifest', manifest, '--report', work / 'stitch.rpt')
    _vivado(args, 'finish_slot_pnr.tcl', run, '--file-dir', path, '--stitched-dcp', stitched, '--run-dir', run,
            '--top', top, '--fpga', slot, '--contain-routing', args.slot_contain_routing, '--holdfix-iters',
            args.holdfix_iters, *cores, '--skip-bb', core)
    routed_edf = run / 'bitstream/pnr_routed.edf'
    audit = ['--routed-edf', routed_edf] if routed_edf.is_file() else []
    probes = run / 'probed_core_nets.txt'
    if probes.is_file() and probes.stat().st_size:
        audit.extend(['--probed-nets', probes])
    _java(args, 'PostRouteAudit', '--manifest', manifest, '--routed-dcp', run / 'bitstream/pnr_routed.dcp',
          *audit, '--allow-unprobed-deltas', args.allow_unprobed_deltas)
    return run


def run(args, plan):
    if plan['decision'] == 'fallback':
        print(f"INFO: [UVHS_RAPIDWRIGHT] {plan['reason']}; falling back to standard UVHS flow", flush=True)
        return _run_native(args)
    log = args.work_dir / 'backend_run.log'
    log.unlink(missing_ok=True)
    root = args.work_dir / 'rapidwright'
    core, config = plan['core_module'], plan['config']
    entry, candidates = _core(args, plan, root / 'ooc')
    bb_dir = root / 'blackbox'
    bb_dir.mkdir(parents=True, exist_ok=True)
    staged_bb = bb_dir / f'{core}.dcp'
    shutil.copyfile(entry / 'core.dcp', staged_bb)
    boxes = args.extra_blackboxes.split() + [f'{core}={staged_bb}']
    _make(args, '_uvhs_frontend_run', 'UVHS_EXTRA_BLACKBOXES=' + ' '.join(boxes))
    strat_name = re.sub(r'^Strategy_', '', args.strategy)
    _make(args, 'uvhs_backend', 'UVHS_PNR_GEN_ONLY=1', 'UVHS_PNR_DUMP_PRE_WR_BIT=1',
          f'UVHS_PNR_STRATEGY={strat_name}')
    slots, sockets = _discover(args, root, core)
    total = sum(map(len, sockets.values()))
    try:
        if total != plan['instance_count'] or total < 2:
            raise ValueError(f"discovered {total} sockets, expected {plan['instance_count']}")
        placements = ooc.solve_slot_placements(candidates, args.platform, sockets, config.get('reserved_crs'))
    except ValueError as exc:
        if args.mode == 'on':
            raise
        print(f'INFO: [UVHS_RAPIDWRIGHT] {exc}; re-running standard UVHS flow without injected blackbox', flush=True)
        return _run_native(args, clear_hw_dat=True)

    patches = config.get('init_patches', []) + args.init_patches.split()
    all_sockets = [c['socket'] for p in placements.values() for c in p['placements']]
    unmatched = [p for p in patches if not any(p.startswith(s + '/') for s in all_sockets)]
    if unmatched:
        raise ValueError(f'unmatched init_patch(es): {unmatched}')

    def execute(slot):
        return _run_slot(args, slot, slots[slot], placements[slot], root / 'slots' / slot, core, entry, patches)

    if args.parallel == '1' and len(slots) > 1:
        with ThreadPoolExecutor(max_workers=len(slots)) as pool:
            runs = list(pool.map(execute, slots))
    else:
        runs = list(map(execute, slots))
    signoff = root / 'signoff'
    _run('bash', ROOT / 'scripts/run_signoff.sh', '--project-dir', args.work_dir, '--work-dir', signoff,
         '--strategy', args.strategy, '--platform', args.signoff_platform, '--threads', args.threads,
         *(['--parallel'] if args.parallel == '1' else []),
         *[arg for s, d in zip(slots, runs) for arg in ('--slot', f'{s}={d}')], RAPIDWRIGHT_VIVADO=args.vivado)
    db, backup = args.work_dir / 'hw.dat', root / f'hw.dat.pre_signoff.{os.getpid()}'
    db.rename(backup)
    try:
        (signoff / 'system/hw.dat').rename(db)
    except OSError:
        backup.rename(db)
        raise
    shutil.rmtree(backup)
    log.write_text('RAPIDWRIGHT_AUTO_REUSE_PASS\nUVHS_BACKEND_SUCCESS\n')


if __name__ == '__main__':
    args = parse_args()
    try:
        plan = plan_reuse(args)
    except ValueError as exc:
        sys.exit(f'RAPIDWRIGHT_PLAN decision=error mode={args.mode} reason={exc}')
    if args.command == 'plan':
        print(f"RAPIDWRIGHT_PLAN decision={plan['decision']} mode={args.mode} core_module={plan['core_module']} "
              f"instances={plan['instance_count']} pblocks={','.join(plan['source_pblocks'])} "
              f"cache_key={plan['cache_key']} cache_hit={int(plan['cache_hit'])} reason={plan['reason']}")
    else:
        try:
            run(args, plan)
        except ValueError as exc:
            sys.exit(f'ERROR: {exc}')
