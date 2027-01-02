import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import ooc_cache as ooc


class Files(unittest.TestCase):
    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.jar = self.write('rw.jar', 'jar')
        self.flist = self.write('rtl.f', '+incdir+inc\npkg.sv\nleaf.sv\ncore.sv\nshell.sv')
        self.write('pkg.sv', '`include "cfg.svh"\npackage types; endpackage')
        self.write('leaf.sv', 'module Leaf; types::word w; endmodule')
        self.write('core.sv', 'module SameLane; Leaf #(.W(2)) x[1:0](); endmodule')
        self.write('inc/cfg.svh', '`define SIZE 1')
        self.write('inc/extra.svh', '`define EXTRA 1')
        self.write('shell.sv', '`include "extra.svh"\nmodule FpgaTop; Wrap a(), b(); endmodule '
                               'module Wrap; SameLane u(); endmodule module Unused; SameLane #(.W(1)) x(); endmodule')
        self.out = self.root / 'rapidwright/ooc'
        self.write(self.out / 'core.dcp', 'dcp')
        self.write(self.out / 'core.edf', 'edf')
        self.write(self.out / 'route.rpt', '# of unrouted nets : 0\n# of nets with routing errors : 0')
        self.write(self.out / 'timing.rpt', 'WNS(ns) WHS(ns)\n-------\n-0.3 0 0 1 0.02')
        self.write(self.out / 'hold_ooc.rpt', 'Slack (MET) : 0.01ns')
        self.reloc = self.write(self.out / 'reloc.tsv', '''CORE_BOUNDS slrs=0 crs=S0X1Y5 sites=3 cells=4
CANDIDATE target=SAME drow=0 pblock=src crs=S0X1Y5 bad_sites=0 bad_pips=0
CANDIDATE target=DROW=-120 drow=-120 pblock=dst crs=S0X1Y4 bad_sites=0 bad_pips=0''')


class CoreTests(Files):
    def test_detection(self):
        found = ooc.detect_multicore(self.flist, 'boom', 'vu19p')
        self.assertEqual((found['eligible'], found['instance_count']), (True, 2))
        self.assertFalse(ooc.detect_multicore(self.flist, 'unknown', 'vu19p')['eligible'])
        for inst in ('#(.W(1)) a(), b()', 'a[1:0](), b[1:0]()'):
            self.write('shell.sv', f'module FpgaTop; SameLane {inst}; endmodule')
            self.assertIn('parameterized', ooc.detect_multicore(self.flist, 'boom', 'vu19p')['reason'])

    def test_closure_and_key(self):
        def key(all_sources=False):
            defs, _, files, headers = ooc.resolve_core_closure(self.flist, 'SameLane', all_sources=all_sources)
            return ooc.compute_cache_key('SameLane', 'part', 'v', [], 1, 0, 0.25, defs, [], files, headers,
                                         rapidwright_id=ooc.sha256_file(self.jar))

        original, explicit = key(), key(True)
        self.write('inc/extra.svh', '`define EXTRA 2')
        self.assertNotEqual(explicit, key(True))
        self.write('shell.sv', 'module FpgaTop; endmodule')
        self.assertEqual(original, key())
        for name in ('core.sv', 'leaf.sv', 'pkg.sv', 'inc/cfg.svh', 'rw.jar'):
            before = key()
            self.write(name, (self.root / name).read_text() + '\n// edit')
            self.assertNotEqual(before, key(), name)

    def test_reports(self):
        self.assertEqual(ooc.parse_ooc_reports(self.out), (-0.3, 0.01))
        self.write(self.out / 'hold_ooc.rpt', 'Slack (VIOLATED) : -0.01ns')
        self.assertRaisesRegex(ValueError, 'hold', ooc.parse_ooc_reports, self.out)
        self.write(self.out / 'timing.rpt', 'WNS(ns) WHS(ns)\n-------\nNA 0 0 1 NA')
        for hold in ('No timing paths found.', 'Slack : inf'):
            self.write(self.out / 'hold_ooc.rpt', hold)
            self.assertEqual(ooc.parse_ooc_reports(self.out), (None, None))
        self.write(self.out / 'route.rpt', '# of unrouted nets : 0\n# of nets with routing errors : 1')
        self.assertRaisesRegex(ValueError, 'routing', ooc.parse_ooc_reports, self.out)

    def test_atomic_cache(self):
        for field in ('CORE_BOUNDS', 'sites', 'CANDIDATE'):
            bad = self.write('bad.tsv', self.reloc.read_text().replace(field, 'bad'))
            self.assertRaises(ValueError, ooc.parse_reloc_report, bad)
        candidates = ooc.parse_reloc_report(self.reloc)
        args = (self.root, 'SameLane', 'vp1902', 'ab' * 32, 'part', '2024.2')
        old = ooc.publish_ooc(*args, self.out, candidates)
        self.write(self.out / 'core.edf', '')
        self.assertRaises(ValueError, ooc.publish_ooc, *args, self.out, candidates)
        self.assertEqual(ooc.lookup_ooc(*args)[0], old)
        (old / 'core.dcp').chmod(0o644)
        self.write(old / 'core.dcp', 'corrupt')
        self.assertIsNone(ooc.lookup_ooc(*args))

    def test_placement(self):
        select = ooc.select_source_pblocks
        self.assertEqual(select('boom', 'vu19p', 1), ['CLOCKREGION_X1Y6:CLOCKREGION_X6Y8'])
        for n, y in enumerate([1, 4, 5, 5, 5], 1):
            self.assertEqual(select('boom', 'vp1902', n), [f'CLOCKREGION_S0X1Y{y}:CLOCKREGION_S0X7Y5'])

        same, shift = ooc.parse_reloc_report(self.reloc)
        targets = ['SAME', 'SLR1', 'SLR3', 'SLR0']
        vu = [dict(same, target=t, crs=[f'X1Y{i}']) for i, t in enumerate(targets)]
        slots = ooc.solve_slot_placements(vu[::-1], 'vu19p', {0: [], 4: list('abcd')})
        self.assertEqual(slots[0], dict(mode='native', placements=[]))
        self.assertEqual([p['target'] for p in slots[4]['placements']], targets)
        vu[0]['crs'] = ['X1Y1', 'X1Y2']
        pair = ooc.solve_slot_placements(vu, 'vu19p', {2: ['a', 'b']}, reserved_crs={2: ['X1Y3']})
        self.assertEqual([p['target'] for p in pair[2]['placements']], ['SLR1', 'SLR3'])
        vp = [dict(shift, target=f'DROW={d}', drow=d, crs=[f'S0X1Y{5 + d // 120}']) for d in (-120, -240, -360, -480)]
        same['crs'].append('S1X1Y5')
        placed = ooc.solve_slot_placements(vp + [same], 'vp1902', {3: list('abc')})
        self.assertEqual([p['drow'] for p in placed[3]['placements']], [0, -240, -480])
        bad = [dict(shift, target='SLR1'), dict(shift, target='DROW=-242', drow=-242)]
        bad.extend(dict(shift, crs=['S0X1Y4', cr]) for cr in ('S1X1Y4', 'S0X1Y0', 'S0X1Y6'))
        self.assertRaisesRegex(ValueError, 'cannot fit', ooc.solve_slot_placements, bad, 'vp1902', {1: ['a']})

