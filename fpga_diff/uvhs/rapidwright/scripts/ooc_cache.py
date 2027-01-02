#!/usr/bin/env python3
"""Select, cache and place a reusable RapidWright OOC core."""
import hashlib
import json
import math
import os
import re
import shutil
import sys
from collections import deque
from datetime import datetime
from functools import lru_cache
from itertools import combinations
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'compilation'))
from anchor_manager import detect_vivado_version, sha256_file

PRESETS = json.loads((Path(__file__).resolve().parents[1] / 'presets.json').read_text())


def cpu_preset(cpu):
    entry = PRESETS['cpus'].get(cpu, {})
    return PRESETS['cpus'].get(entry, {}) if isinstance(entry, str) else entry


def parse_filelist(path):
    path = Path(path).absolute()
    defines, incdirs, files = [], [], []
    for line in map(str.strip, path.read_text().splitlines()):
        if not line or line.startswith(('#', '//')):
            continue
        if line.startswith('+define+'):
            defines.append(line[8:])
        elif line.startswith('+incdir+'):
            incdirs.append(path.parent / line[8:])
        elif Path(line).suffix in ('.v', '.sv', '.vh', '.svh'):
            files.append(path.parent / line)
        else:
            raise ValueError(f'unsupported filelist entry: {line}')
    return defines, incdirs, files


def write_core_filelist(out_path, defines, incdirs, ordered_closure_files):
    lines = [f'+define+{d}' for d in defines] + [f'+incdir+{d}' for d in incdirs]
    Path(out_path).write_text('\n'.join(lines + list(map(str, ordered_closure_files))) + '\n')


def _rtl(path):
    includes = []

    def strip(m):
        if m[1]:
            includes.append(m[1])
        # Keep literal identity in parameter overrides without parsing its contents as RTL.
        return '"' + m[0].encode().hex() + '"' if m[0].startswith('"') else ' '

    return re.sub(r'//[^\n]*|/\*.*?\*/|`include\s+"([^"]+)"|"(?:\\.|[^"\\])*"', strip,
                  path.read_text(), flags=re.S), includes


def _index(files):
    modules, bodies, packages = {}, {}, {}
    for path in files:
        for m in re.finditer(r'\b(module|package)\s+(?:automatic\s+)?([\w$]+)\b(.*?)\bend\1\b', _rtl(path)[0], re.S):
            if m[1] == 'module':
                modules.setdefault(m[2], []).append(path)
                bodies[m[2]] = m[3]
            else:
                packages[m[2]] = path
    return modules, bodies, packages


def _end_paren(text, start):
    depth = 0
    for m in re.compile(r'[()]').finditer(text, start):
        depth += 1 if m[0] == '(' else -1
        if not depth:
            return m.end()
    raise ValueError('unbalanced RTL parentheses')


def _instances(text, index):
    for m in re.finditer(r'\b([\w$]+)(?:\s*#\s*(?=\()|\s+(?=[\w$]+\s*(?:\[[^\]]*\]\s*)*\())', text):
        if m[1] not in index:
            continue
        start, params = m.end(), ''
        if '#' in m[0]:
            end = _end_paren(text, start)
            params = '#' + re.sub(r'\s+', '', text[start:end])
            start = end
        while inst := re.compile(r'\s*[\w$]+((?:\s*\[[^\]]*\])*)\s*\(').match(text, start):
            yield m[1], params + re.sub(r'\s+', '', inst[1])
            end = _end_paren(text, inst.end() - 1)
            if not (comma := re.compile(r'\s*,').match(text, end)):
                break
            start = comma.end()


def detect_multicore(filelist, cpu, platform, core_module='', config=None):
    core = core_module or (config or {}).get('core_module')
    names = [core] if core else cpu_preset(cpu).get('core_modules', [])
    if not names:
        return dict(eligible=False, reason=f'no RapidWright preset for CPU {cpu!r}', core_module='', instance_count=0)
    index, bodies, _ = _index(parse_filelist(filelist)[2])
    found = [name for name in names for _ in index.get(name, [])]
    if len(found) != 1:
        return dict(eligible=False, reason=f'expected a unique core definition from {names}, found {found}')
    core = found[0]
    top = 'FpgaTop' if 'FpgaTop' in index else 'fpga_top_debug'
    if top not in index:
        return dict(eligible=False, reason='missing FpgaTop or fpga_top_debug')

    @lru_cache(None)
    def overrides(parent):
        return [p for name, param in _instances(bodies[parent], index)
                for p in ([param] if name == core else overrides(name))]

    params = overrides(top)
    if len(params) < 2:
        reason = f'fewer than two reachable instances of {core}'
    elif any(params):
        reason = f'parameterized or arrayed {core} instances are unsupported for automatic OOC reuse'
    else:
        reason = ''
    return dict(eligible=not reason, reason=reason, core_module=core, instance_count=len(params))


def resolve_core_closure(filelist, core_module, all_sources=False):
    defines, incdirs, files = parse_filelist(filelist)
    index, _, packages = _index(files)
    if len(index.get(core_module, [])) != 1:
        raise ValueError(f'undefined or ambiguous core module: {core_module}')
    order = {path: i for i, path in enumerate(files)}
    macros = [p for p in reversed(files) if p.suffix in ('.vh', '.svh')]
    pending = deque(files if all_sources else index[core_module])
    closure, headers = set(), {}
    while pending:
        path = pending.popleft()
        if path in closure:
            continue
        closure.add(path)
        while macros and order[macros[-1]] < order.get(path, -1):
            pending.append(macros.pop())
        text, includes = _rtl(path)
        pending.extend(p for name, _ in _instances(text, index) for p in index[name])
        pending.extend(packages[k] for k in re.findall(r'\b([\w$]+)\s*::', text) if k in packages)
        for name in includes:
            header = next(((d / name).resolve() for d in [path.parent, *incdirs] if (d / name).is_file()), None)
            if not header:
                raise ValueError(f'unresolved include {name} in {path}')
            headers[header] = None
            pending.append(header)
    return defines, incdirs, [p for p in files if p in closure], list(headers)


def select_source_pblocks(cpu, platform, cores_per_fpga, config=None, override_pblocks=None):
    device = PRESETS['platforms'][platform]
    if not 1 <= cores_per_fpga <= device['max_cores_per_fpga']:
        raise ValueError(f'unsupported core count for {platform}: {cores_per_fpga}')
    custom = override_pblocks or (config or {}).get('ooc_pblocks')
    if custom:
        return custom
    if platform == 'vu19p':
        preset = cpu_preset(cpu).get(platform, {})
        single = preset.get('single_slr_pblocks', device['default_single_slr_pblocks'])
        return preset.get('cross_fpga_pblocks', single) if cores_per_fpga == 1 else single
    x0, x1 = device['interior_cr_x']
    y0, y1 = device['interior_cr_y']
    height = (y1 - y0 + 1) // cores_per_fpga
    prefix = 'CLOCKREGION_' + device['source_slr']
    return [f'{prefix}X{x0}Y{y1 + 1 - height}:{prefix}X{x1}Y{y1}']


def compute_cache_key(core_module, part, vivado_version, pblocks, contain_routing, allow_internal_bufg,
                      hold_uncertainty, defines, constraints_sha256, closure, included_headers, rapidwright_id=''):
    inputs = dict(schema_version=1, core_module=core_module, part=part, vivado_version=vivado_version,
                  rapidwright_id=rapidwright_id, pblocks=sorted(pblocks), contain_routing=contain_routing,
                  allow_internal_bufg=allow_internal_bufg, hold_uncertainty=hold_uncertainty, defines=defines,
                  constraints_sha256=constraints_sha256,
                  closure=[[Path(p).name, sha256_file(p)] for p in closure],
                  included_headers=[[Path(p).name, sha256_file(p)] for p in included_headers])
    return hashlib.sha256(json.dumps(inputs, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def parse_ooc_reports(ooc_dir):
    root = Path(ooc_dir)
    route = (root / 'route.rpt').read_text()
    counts = {k: int(v.replace(',', '')) for k, v in re.findall(r'# of ([a-z ]+?)[ .:\t]+([\d,]+)', route)}
    if (counts.get('nets with routing errors') != 0 or counts.get('unrouted nets', 0) or
            counts.get('routable nets') != counts.get('fully routed nets') or
            not ('unrouted nets' in counts or 'routable nets' in counts)):
        raise ValueError('incomplete routing or routing errors')
    timing = (root / 'timing.rpt').read_text()
    row = re.search(r'WNS\(ns\).*WHS\(ns\).*\n[ \t-]+\n([^\n]+)', timing)
    if not row or len(row[1].split()) < 5:
        raise ValueError('missing timing summary')
    cols = row[1].split()
    wns, whs = (None if cols[i] in ('NA', 'N/A') else float(cols[i]) for i in (0, 4))
    hold = (root / 'hold_ooc.rpt').read_text()
    slacks = re.findall(r'Slack \(\w+\)\s*:\s*(\S+)ns', hold)
    unconstrained = whs is None and bool(re.search(r'No (?:timing )?paths found|Slack\s*:\s*inf\b', hold))
    if not slacks and not unconstrained:
        raise ValueError('missing hold slack')
    values = [float(s) for s in slacks] + ([] if whs is None else [whs])
    if any(not math.isfinite(s) or s < 0 for s in values):
        raise ValueError('invalid OOC hold slack')
    return wns, min(values, default=None)


def _check_candidates(candidates):
    if not isinstance(candidates, list) or not candidates:
        raise ValueError('missing relocation candidates')
    for c in candidates:
        target, dr = c['target'], c['drow']
        valid = target == 'SAME' if dr == 0 else target == f'DROW={dr}' or re.fullmatch(r'SLR[0-3]', target)
        if (type(dr) is not int or not valid
                or not isinstance(c['pblock'], str) or not c['pblock'] or not isinstance(c['crs'], list) or not c['crs']
                or not all(re.fullmatch(r'(?:S\d+)?X\d+Y\d+', cr) for cr in c['crs'])
                or any(type(c[k]) is not int or c[k] < 0 for k in ('bad_sites', 'bad_pips'))):
            raise ValueError('invalid relocation candidate')


def parse_reloc_report(path):
    candidates = []
    for i, line in enumerate(Path(path).read_text().splitlines()):
        kind, *fields = line.split()
        if kind != ('CORE_BOUNDS' if i == 0 else 'CANDIDATE'):
            raise ValueError(f'unexpected relocation record: {kind}')
        row = dict(field.split('=', 1) for field in fields)
        if i == 0:
            if (not re.fullmatch(r'\d+(?:,\d+)*', row.get('slrs', ''))
                    or not all(row.get(k, '').isdigit() for k in ('sites', 'cells'))):
                raise ValueError('invalid CORE_BOUNDS')
            continue
        row['crs'] = row['crs'].split(',')
        for key in ('drow', 'bad_sites', 'bad_pips'):
            row[key] = int(row[key])
        candidates.append(row)
    _check_candidates(candidates)
    return candidates


def lookup_ooc(cache_dir, core_module, platform, cache_key, part, vivado_version):
    current = Path(cache_dir) / core_module / platform / cache_key[:16] / 'current'
    try:
        entry = current.resolve(strict=True)
        meta = json.loads((entry / 'ooc_meta.json').read_text())
        whs = meta['whs_ns']
        if (meta['cache_key'], meta['part'], meta['vivado_version']) != (cache_key, part, vivado_version):
            return None
        if meta['routed_ok'] is not True or (whs is not None and
                (type(whs) not in (int, float) or not 0 <= whs < math.inf)):
            return None
        _check_candidates(meta['reloc_candidates'])
        for ext in ('dcp', 'edf'):
            path = entry / f'core.{ext}'
            if not path.stat().st_size or meta[f'core_{ext}_sha256'] != sha256_file(path):
                return None
        return entry, meta
    except (OSError, ValueError, KeyError, TypeError):
        return None


def publish_ooc(cache_dir, core_module, platform, cache_key, part, vivado_version, ooc_dir, reloc_candidates):
    wns, whs = parse_ooc_reports(ooc_dir)
    _check_candidates(reloc_candidates)
    base = Path(cache_dir) / core_module / platform / cache_key[:16]
    dest = base / f'{datetime.now():%Y%m%d_%H%M%S_%f}_{os.getpid()}'
    dest.mkdir(parents=True)
    meta = dict(cache_key=cache_key, part=part, vivado_version=vivado_version, routed_ok=True,
                wns_ns=wns, whs_ns=whs, reloc_candidates=reloc_candidates)
    for ext in ('dcp', 'edf'):
        path = dest / f'core.{ext}'
        shutil.copyfile(Path(ooc_dir) / path.name, path)
        if not path.stat().st_size:
            raise ValueError(f'empty {path.name}')
        meta[f'core_{ext}_sha256'] = sha256_file(path)
    (dest / 'ooc_meta.json').write_text(json.dumps(meta, indent=2) + '\n')
    for path in [*dest.iterdir(), dest]:
        path.chmod(path.stat().st_mode & ~0o222)
    link = base / f'.current.{os.getpid()}'
    link.unlink(missing_ok=True)
    link.symlink_to(dest.name)
    link.replace(base / 'current')
    return dest


def solve_slot_placements(candidates, platform, slot_sockets, reserved_crs=None):
    """Return per-slot mode and placements in socket order, using exact occupied CRs."""
    versal = platform == 'vp1902'
    preference = ['SAME'] + PRESETS['platforms'][platform].get('slr_preference', [])
    valid = [c for c in candidates if c['bad_sites'] == c['bad_pips'] == 0]
    if versal:
        vp = PRESETS['platforms']['vp1902']
        y0, y1 = vp['interior_cr_y']
        slr = vp['source_slr']
        valid = [c for c in valid if c['target'] == 'SAME' or (
            not c['target'].startswith('SLR') and c['drow'] % 120 == 0
            and all(cr.startswith(slr + 'X') and y0 <= int(cr.split('Y')[1]) <= y1 for cr in c['crs']))]

    def fits(options, used, count):
        if not count:
            yield []
            return
        for i, c in enumerate(options):
            if used.isdisjoint(c['crs']):
                for rest in fits(options[i + 1:], used.union(c['crs']), count - 1):
                    yield [c, *rest]

    def spacing(choice):
        bands = [{int(cr.split('Y')[1]) for cr in c['crs']} for c in choice]
        return choice[0]['target'] == 'SAME', min(abs(x - y) for a, b in combinations(bands, 2) for x in a for y in b)

    result = {}
    for slot, sockets in slot_sockets.items():
        reserved = reserved_crs.get(slot, []) if isinstance(reserved_crs, dict) else reserved_crs
        options = sorted(valid, key=lambda c: preference.index(c['target']) if c['target'] in preference else len(preference))
        choices = fits(options, set(reserved or []), len(sockets))
        chosen = max(choices, key=spacing, default=None) if versal and len(sockets) > 1 else next(choices, None)
        if chosen is None:
            raise ValueError(f'{slot}: cannot fit {len(sockets)} disjoint cores')
        result[slot] = dict(mode='reuse' if sockets else 'native',
                            placements=[dict(c, socket=s) for s, c in zip(sockets, chosen)])
    return result
