#!/usr/bin/env python3
"""Plan or run single-RP VP1902 Abstract Shell reuse after uvhs_project."""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from collections import deque
from functools import lru_cache
from pathlib import Path
from tempfile import mkdtemp

from make_rp_stub import extract_module_stub, mask_comments

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT.parent / 'rapidwright/scripts'))
from ooc_cache import _end_paren, _index, _rtl, detect_vivado_version, parse_filelist, sha256_file

PRESETS = json.loads((ROOT / 'presets.json').read_text())
ARTIFACTS = {'parent_routed.dcp': 'parent', 'rp_cell.txt': 'parent', 'static_routed.dcp': 'shells',
             'abs_shell.dcp': 'shells', 'base.ports': 'ooc'}


def parse_args(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=['plan', 'run'])
    p.add_argument('--mode', choices=['off', 'auto', 'on'], default='auto')
    for name in ('fpga-diff-dir', 'work-dir', 'core-dir', 'filelist'):
        p.add_argument('--' + name, type=lambda s: Path(s).resolve(), required=True)
    p.add_argument('--cache-dir', type=lambda s: Path(s).absolute() if s else None, required=True)
    for name in ('cpu', 'platform', 'keep-fpgas', 'slot', 'slr', 'rp-mod', 'rp-cell', 'module-file', 'pblock-range',
                 'ooc-filelist', 'extra-rtl', 'probe-tcl', 'cpu-freq-hz', 'global-clocks', 'extra-blackboxes',
                 'incr-dcp', 'pnr-fpgas', 'lut-fill-rate', 'lut6-fill-rate'):
        p.add_argument('--' + name, default='')
    for name, default in [('make', 'make'), ('vivado', 'vivado'), ('part', 'xcvp1902-vsva6865-2MP-e-S'),
                          ('strategy', 'Strategy_uv_high_fanout_explore'), ('threads', '8'), ('pr-verify', '1'),
                          ('skip-bitstream', '0'), ('no-diff', '0'), ('hostif', 'GBUS'), ('ddr-ecc', '1'),
                          ('pnr-gen-only', '0'), ('incr-mode', 'auto'), ('rapidwright-mode', 'auto')]:
        p.add_argument('--' + name, default=default)
    return p.parse_args(argv)


def _instances(text, index):
    for m in re.finditer(r'\b([\w$]+)(?:\s*(#)\s*(?=\()|\s+(?=[\w$]+\s*(?:\[[^\]]*\]\s*)*\())', text):
        if m[1] not in index:
            continue
        start = _end_paren(text, m.end()) if m[2] else m.end()
        while inst := re.compile(r'\s*([\w$]+)((?:\s*\[[^\]]*\])*)\s*\(').match(text, start):
            yield m[1], inst[1], bool(m[2] or inst[2])
            end = _end_paren(text, inst.end() - 1)
            if not (comma := re.compile(r'\s*,').match(text, end)):
                break
            start = comma.end()


def _static_rtl(args, plan):
    defines, incdirs, sources = parse_filelist(args.filelist)
    files = [p.resolve() for p in sources]
    index, bodies, packages = _index(files)
    rp = plan['rp_mod']
    if len(index.get(rp, [])) != 1:
        raise ValueError(f'expected a unique definition of {rp}')
    rp_file = index[rp][0]
    plan['module_file'] = rp_file.relative_to(args.core_dir)
    if args.module_file and (args.core_dir / args.module_file).resolve() != rp_file:
        raise ValueError(f'DFX_MODULE_FILE does not define {rp}')
    top = 'FpgaTop' if 'FpgaTop' in index else 'fpga_top_debug'
    if top not in index:
        raise ValueError('missing FpgaTop or fpga_top_debug')

    # UVHS wrappers and IP stubs can sit above FpgaTop. Never follow edges into the RP.
    graph = {}

    def visit(seeds):
        queue = deque(seeds)
        added = []
        while queue:
            module = queue.popleft()
            if module not in graph:
                added.extend(index[module])
                graph[module] = list(_instances(bodies[module], index))
                queue.extend(child for child, _, _ in graph[module] if child != rp)
        return added

    static_files = {p for p in files if args.core_dir not in p.parents}
    static_files.update(visit([top] + [name for name, src in index.items() if src[0] in static_files]))

    @lru_cache(None)
    def paths(module):
        hits = []
        for child, inst, param in graph[module]:
            if child == rp:
                hits.append((inst, param))
            else:
                hits.extend((inst + '.' + path, param or flag) for path, flag in paths(child))
        return hits

    hits = paths(top)
    if len(hits) != 1 or hits[0][1]:
        raise ValueError(f'expected one reachable non-parameterized, non-arrayed instance of {rp}, found {len(hits)}')
    hier = plan['rp_hier'] = hits[0][0]
    cell = args.rp_cell.replace('/', '.')
    if cell and cell != hier and not cell.endswith('.' + hier):
        raise ValueError(f'DFX_RP_CELL does not match {hier}')
    source = rp_file.read_text()
    stub = extract_module_stub(source, rp)
    signature = ' '.join(re.findall(r'[\w$]+|\S', mask_comments(stub)))

    pending = deque(p for p in files if p in static_files)
    macros = deque(i for i, p in enumerate(files) if p.suffix in ('.vh', '.svh'))
    order = {p: i for i, p in enumerate(files)}
    static, headers = {}, {}
    while pending:
        path = pending.popleft()
        if path in static:
            continue
        while macros and macros[0] < order.get(path, -1):
            pending.append(files[macros.popleft()])
        text, includes = _rtl(path)
        if path == rp_file:
            # A static sibling shares the file. Preserve it during both hashing and elaboration.
            pattern = rf'\bmodule\s+{re.escape(rp)}\b.*?\bendmodule\b'
            match = re.search(pattern, mask_comments(source), re.S)
            plan['stub_source'] = source[:match.start()] + stub + source[match.end():]
            static[path] = hashlib.sha256(plan['stub_source'].encode()).hexdigest()
            text = re.sub(pattern, lambda _: stub, text, flags=re.S)
            includes = [name for name in includes if f'"{name}"' in plan['stub_source']]
        else:
            static[path] = sha256_file(path)
        if path in headers or path.suffix in ('.vh', '.svh'):
            pending.extend(visit(child for child, _, _ in _instances(text, index) if child != rp))
        pending.extend(packages[k] for k in re.findall(r'\b([\w$]+)\s*::', text) if k in packages)
        for name in includes:
            header = next(((d / name).resolve() for d in [path.parent, *incdirs] if (d / name).is_file()), None)
            if not header:
                if name == 'DifftestMacros.svh' and 'NO_DIFF' in defines:
                    continue
                raise ValueError(f'unresolved include {name} in {path}')
            headers[header] = name
            pending.append(header)
    return dict(defines=defines, rp_stub_sha256=hashlib.sha256(signature.encode()).hexdigest(),
                static_files=[[str(p.relative_to(args.core_dir)) if args.core_dir in p.parents else p.name, static[p]]
                              for p in files if p in static],
                static_headers=[[name, static[p]] for p, name in headers.items()])


def _lookup(plan):
    try:
        entry = (plan['cache'] / 'current').resolve(strict=True)
        meta = json.loads((entry / 'meta.json').read_text())
        if any(meta[k] != v for k, v in plan['meta'].items()):
            return None
        if not (entry / plan['slot_dir'] / 'strategy.tcl').is_file():
            return None
        for name in ARTIFACTS:
            path = entry / name
            if not path.stat().st_size or sha256_file(path) != meta['sha256'][name]:
                return None
        return entry
    except (OSError, ValueError, KeyError, TypeError):
        return None


def plan_dfx(args):
    preset = PRESETS.get(args.cpu, {})
    rp = args.rp_mod or preset.get('rp_module', '')
    pblock = args.pblock_range or preset.get('pblock_range', '')
    slot = args.keep_fpgas.strip().upper()
    plan = dict(decision='fallback', reason='', rp_mod=rp, rp_hier='', pblock_range=pblock,
                slot=slot, shell_key='', cache_hit=False)
    if args.mode == 'off':
        return dict(plan, reason='UVHS_DFX=off')
    try:
        if args.platform != 'vp1902':
            raise ValueError('DFX requires UVHS_PLATFORM=VP1902')
        if not re.fullmatch(r'B\d+\.F\d+', slot):
            raise ValueError('DFX requires a single slot in UVHS_KEEP_FPGAS')
        if args.slot and args.slot.upper() != slot:
            raise ValueError('DFX_SLOT does not match UVHS_KEEP_FPGAS')
        for name, conflict in [('UVHS_PNR_GEN_ONLY', args.pnr_gen_only == '1'), ('UVHS_PNR_INCR_DCP', args.incr_dcp),
                               ('UVHS_PNR_INCR_MODE', args.incr_mode != 'auto'), ('UVHS_PNR_FPGAS', args.pnr_fpgas),
                               ('UVHS_RAPIDWRIGHT=on', args.rapidwright_mode == 'on'),
                               ('DFX_SKIP_BITSTREAM', args.skip_bitstream == '1')]:
            if conflict:
                raise ValueError(f'{name} conflicts with automatic DFX')
        slr = plan['slr'] = int(args.slr or preset.get('slr', 1))
        if not rp:
            raise ValueError(f'no DFX preset for CPU {args.cpu!r}; set DFX_RP_MOD and DFX_PBLOCK_RANGE')
        region = rf'CLOCKREGION_S{slr}X\d+Y\d+'
        if not re.fullmatch(f'{region}:{region}', pblock):
            raise ValueError(f'expected DFX_PBLOCK_RANGE on SLR{slr}')
        boxes = []
        for item in args.extra_blackboxes.split():
            mod, dcp = item.split('=', 1)
            boxes.append((mod, (args.work_dir / dcp).resolve()))
        if any(mod == rp for mod, _ in boxes):
            raise ValueError(f'UVHS_EXTRA_BLACKBOXES already defines {rp}')
        plan['extra_blackboxes'] = [f'{mod}={dcp}' for mod, dcp in boxes]
        if not args.cache_dir:
            raise ValueError('DFX_CACHE_DIR is empty')
        vivado = shutil.which(args.vivado)
        if not vivado:
            raise ValueError(f'Vivado executable not found: {args.vivado}')
        # The UVHS wrapper uses the Vivado installation selected by UV_XILINX_VIVADO.
        version = detect_vivado_version('' if Path(vivado).name == 'patched_vivado_compat.sh' else os.path.abspath(vivado))
        if not version:
            raise ValueError(f'cannot determine Vivado version: {vivado}')
        rtl = _static_rtl(args, plan)
        probe = ''
        if args.probe_tcl:
            probe = sha256_file(args.probe_tcl)
            script = re.sub(r'#[^\n]*', '', Path(args.probe_tcl).read_text()).replace('/', '.')
            cell = args.rp_cell.replace('/', '.')
            if cell and re.search(rf'(?:^|[^\w$.]){re.escape(cell)}(?:\.|\[|[^\w$]|$)', script):
                raise ValueError(f'UVHS_PROBE_TCL probes inside RP: {cell}')
            paths = {plan['rp_hier'], cell.partition('U_CPU_TOP.')[2]} - {''}
            for net in re.findall(r'U_CPU_TOP\.([\w$.\[\]]+)', script):
                if any(net == path or net.startswith(path + '.') for path in paths):
                    raise ValueError(f'UVHS_PROBE_TCL probes inside RP: {net}')
        uv_root = os.environ.get('UV_ROOT')
        meta = dict(part=args.part, vivado_version=version, slot=slot, strategy=args.strategy, rp_mod=rp, rp_cell=args.rp_cell)
        inputs = dict(schema_version=1, platform=args.platform, uvhs_id=Path(uv_root).resolve().name if uv_root else '',
                      slr=slr, pblock_range=pblock, rp_hier=plan['rp_hier'], no_diff=args.no_diff, hostif=args.hostif,
                      ddr_ecc=args.ddr_ecc, cpu_freq_hz=args.cpu_freq_hz, global_clocks=args.global_clocks,
                      lut_fill_rate=args.lut_fill_rate, lut6_fill_rate=args.lut6_fill_rate,
                      extra_blackboxes=sorted((mod, sha256_file(dcp)) for mod, dcp in boxes), probe_sha256=probe,
                      **meta, **rtl)
        key = hashlib.sha256(json.dumps(inputs, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        plan.update(shell_key=key, meta=dict(meta, shell_key=key), cache=args.cache_dir / (args.cpu or 'custom') / rp / key[:16],
                    slot_dir=Path('hw.dat/Compile/PnR', *slot.split('.'), 'vivado/Rundir', args.strategy))
        entry = _lookup(plan)
        plan.update(decision='reuse', entry=entry, cache_hit=bool(entry))
    except (OSError, ValueError) as exc:
        if args.mode == 'on':
            raise ValueError(str(exc)) from exc
        plan['reason'] = str(exc)
    return plan


def _make(args, target, *overrides):
    subprocess.run([args.make, '-C', str(args.fpga_diff_dir), target, 'FPGA_BACKEND=uvhs',
                    f'DFX_ROOT={args.work_dir}/dfx', f'DFX_VIVADO={args.vivado}', f'DFX_THREADS={args.threads}',
                    f'DFX_STRATEGY={args.strategy}', *overrides], check=True)


def _ooc(args, plan, name):
    prefix = args.work_dir / 'dfx/ooc' / name
    _make(args, 'uvhs_dfx_ooc', f'CORE_DIR={args.core_dir}', f"DFX_RP_MOD={plan['rp_mod']}", f'DFX_PART={args.part}',
          f'DFX_FILELIST={args.ooc_filelist}', f'DFX_EXTRA_RTL={args.extra_rtl}', f'DFX_OUT_PREFIX={prefix}')
    return Path(f'{prefix}_synth.dcp'), prefix.with_suffix('.ports')


def _publish(args, plan, ports):
    root, cache = args.work_dir / 'dfx', plan['cache']
    cache.mkdir(parents=True, exist_ok=True)
    entry = Path(mkdtemp(dir=cache))
    hashes = {}
    for name, directory in ARTIFACTS.items():
        path = entry / name
        shutil.copyfile(ports if name == 'base.ports' else root / directory / name, path)
        if not path.stat().st_size:
            raise ValueError(f'empty {name}')
        hashes[name] = sha256_file(path)
    # Signoff patches Tcl files in a private cp -a copy of this template.
    shutil.copytree(args.work_dir / 'hw.dat', entry / 'hw.dat')
    if not (entry / plan['slot_dir'] / 'strategy.tcl').is_file():
        raise ValueError('missing strategy.tcl in DFX template')
    (entry / 'meta.json').write_text(json.dumps(dict(plan['meta'], sha256=hashes), indent=2) + '\n')
    link = cache / f'.current.{entry.name}'
    link.symlink_to(entry.name)
    link.replace(cache / 'current')


def _run_cold(args, plan, prebuilt_ooc=None):
    root, rp = args.work_dir / 'dfx', plan['rp_mod']
    stub = root / 'stub'
    if stub.exists():
        shutil.rmtree(stub)
    _make(args, 'uvhs_dfx_stub', f'CORE_DIR={args.core_dir}', f'DFX_RP_MOD={rp}', f"DFX_MODULE_FILE={plan['module_file']}")
    if 'stub_source' in plan:
        (stub / plan['module_file']).write_text(plan['stub_source'])
    dcp, ports = prebuilt_ooc or _ooc(args, plan, 'base')
    _make(args, '_uvhs_filelist', f'CORE_DIR={stub}')
    boxes = plan['extra_blackboxes'] + [f'{rp}={dcp}']
    _make(args, '_uvhs_frontend_run', f'CORE_DIR={stub}', 'UVHS_EXTRA_BLACKBOXES=' + ' '.join(boxes))
    strategy = re.sub(r'^Strategy_', '', args.strategy)
    _make(args, 'uvhs_backend', 'UVHS_DFX=off', 'UVHS_PNR_GEN_ONLY=1', f'UVHS_PNR_STRATEGY={strategy}')
    (args.work_dir / 'backend_run.log').rename(args.work_dir / 'backend_gen.log')
    _make(args, 'uvhs_dfx_parent', f'DFX_PARENT_DIR={root}/parent',
          f"DFX_SLOT_DIR={args.work_dir / plan['slot_dir']}", f'DFX_RM_DCP={dcp}', f'DFX_RP_MOD={rp}',
          f'DFX_RP_CELL={args.rp_cell}', f"DFX_SLOT={plan['slot']}", f"DFX_SLR={plan['slr']}",
          f"DFX_PBLOCK_RANGE={plan['pblock_range']}", f'DFX_PART={args.part}')
    _make(args, 'uvhs_dfx_export', f'DFX_PARENT_DIR={root}/parent', f'DFX_SHELL_DIR={root}/shells')
    _make(args, 'uvhs_dfx_signoff', f'DFX_SIGNOFF_PROJECT_DIR={args.work_dir}', f'DFX_SIGNOFF_DIR={root}/signoff',
          f"DFX_SIGNOFF_SLOTS={plan['slot']}={root}/parent")
    _publish(args, plan, ports)


def _install_db(staged, db):
    if not db.exists():
        staged.rename(db)
        return
    backup = staged.with_name(f'hw.dat.pre_signoff.{os.getpid()}')
    db.rename(backup)
    try:
        staged.rename(db)
    except OSError:
        backup.rename(db)
        raise
    shutil.rmtree(backup)


def run(args, plan):
    if plan['decision'] == 'fallback':
        print(f"INFO: [UVHS_DFX] {plan['reason']}; falling back to standard UVHS flow", flush=True)
        return _make(args, '_uvhs_after_dfx_fallback')
    log = args.work_dir / 'backend_run.log'
    log.unlink(missing_ok=True)
    root, entry = args.work_dir / 'dfx', plan['entry']
    stage = 'PARENT'
    if not entry:
        _run_cold(args, plan)
    else:
        print(f'INFO: [UVHS_DFX] shell cache hit: {entry}', flush=True)
        dcp, ports = _ooc(args, plan, 'next')
        if (entry / 'base.ports').read_text() != ports.read_text():
            reason = 'RP port signature changed relative to cached shell'
            if args.mode == 'on':
                raise ValueError(reason)
            print(f'INFO: [UVHS_DFX] {reason}; rebuilding parent', flush=True)
            _run_cold(args, plan, prebuilt_ooc=(dcp, ports))
        else:
            stage = 'ABS'
            _make(args, 'uvhs_dfx_abs', f'DFX_PARENT_DIR={entry}', f'DFX_SHELL_DIR={entry}',
                  f"DFX_SLOT_DIR={entry / plan['slot_dir']}", f'DFX_RM_DCP={dcp}', f'DFX_ABS_DIR={root}/abs',
                  f'DFX_PR_VERIFY={args.pr_verify}')
            _make(args, 'uvhs_dfx_signoff', f'DFX_SIGNOFF_PROJECT_DIR={entry}', f'DFX_SIGNOFF_DIR={root}/signoff',
                  f"DFX_SIGNOFF_SLOTS={plan['slot']}={root}/abs")
    _install_db(root / 'signoff/system/hw.dat', args.work_dir / 'hw.dat')
    log.write_text(f'DFX_AUTO_{stage}_PASS\nUVHS_BACKEND_SUCCESS\n')


if __name__ == '__main__':
    args = parse_args()
    try:
        plan = plan_dfx(args)
    except ValueError as exc:
        sys.exit(f'DFX_PLAN decision=error mode={args.mode} reason={exc}')
    if args.command == 'plan':
        print(f"DFX_PLAN decision={plan['decision']} mode={args.mode} rp_mod={plan['rp_mod']} rp_hier={plan['rp_hier']} "
              f"pblock={plan['pblock_range']} shell_key={plan['shell_key']} cache_hit={int(plan['cache_hit'])} reason={plan['reason']}")
    else:
        try:
            run(args, plan)
        except ValueError as exc:
            sys.exit(f'ERROR: {exc}')
