import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import auto_dfx as auto


class DfxTests(unittest.TestCase):
    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.core = self.root / 'base'
        self.work = self.root / 'work'
        self.work.mkdir()
        self.top = self.write('base/rtl/FpgaTop.sv', 'module FpgaTop; Wrap cpu(); Shared s(); endmodule')
        self.wrap = self.write('base/rtl/Wrap.sv', 'module Wrap; NutShell tile(); endmodule')
        self.rp = self.write('base/rtl/Unit.sv', 'module NutShell(input clk); Leaf a(); Shared b(); endmodule')
        self.write('base/rtl/Leaf.sv', 'module Leaf(); endmodule')
        self.write('base/rtl/Shared.sv', 'module Shared; types::word w; endmodule')
        self.write('base/rtl/types.sv', '`include "cfg.svh"\npackage types; endpackage')
        self.write('base/inc/cfg.svh', '`include "bits.vh"')
        self.write('base/inc/bits.vh', '`define BITS 8')
        self.write('base/defs.vh', '`define DEBUG 0')
        self.write('ip.v', 'module IP; endmodule')
        self.flist = self.write('rtl.f', '+define+UVHS\n+incdir+base/inc\nip.v\nbase/defs.vh\n' +
                                ''.join(f'base/rtl/{n}.sv\n' for n in ('FpgaTop', 'Wrap', 'Unit', 'Leaf', 'Shared', 'types')))
        vivado = self.write('2024.2/bin/vivado', 'mock')
        vivado.chmod(0o755)
        self.argv = ['plan', '--cpu', 'nutshell', '--platform', 'vp1902', '--keep-fpgas', 'b0.f3',
                     '--work-dir', str(self.work), '--core-dir', str(self.core), '--fpga-diff-dir', str(self.root),
                     '--filelist', str(self.flist), '--cache-dir', str(self.root / 'cache'), '--vivado', str(vivado)]
        self.args = auto.parse_args(self.argv)

    def plan(self, **flags):
        return auto.plan_dfx(Namespace(**{**vars(self.args), **flags}))

    def test_presets_and_overrides(self):
        plan = self.plan(mode='on')
        self.assertEqual((plan['slot'], plan['rp_mod'], plan['rp_hier']), ('B0.F3', 'NutShell', 'cpu.tile'))
        self.assertEqual(plan['module_file'], Path('rtl/Unit.sv'))
        self.assertNotEqual(self.plan(mode='on', lut_fill_rate='70')['shell_key'], plan['shell_key'])
        self.assertNotEqual(self.plan(mode='on', lut6_fill_rate='35')['shell_key'], plan['shell_key'])
        self.assertEqual(plan['pblock_range'], 'CLOCKREGION_S1X2Y1:CLOCKREGION_S1X5Y2')
        output = subprocess.check_output([sys.executable, '-B', auto.__file__, *self.argv], text=True)
        self.assertEqual(output, 'DFX_PLAN decision=reuse mode=auto rp_mod=NutShell rp_hier=cpu.tile '
                         f"pblock={plan['pblock_range']} shell_key={plan['shell_key']} cache_hit=0 reason=\n")
        self.assertEqual(self.plan(cpu='boom')['pblock_range'], 'CLOCKREGION_S1X1Y2:CLOCKREGION_S1X4Y5')
        custom = self.plan(cpu='kmh', mode='on', rp_mod='Leaf', module_file='rtl/Leaf.sv',
                           rp_cell='U_CPU_TOP/cpu/tile/a', pblock_range=plan['pblock_range'], keep_fpgas=' b0.f2 ')
        self.assertEqual((custom['slot'], custom['rp_hier']), ('B0.F2', 'cpu.tile.a'))

    def test_modes_and_conflicts(self):
        self.assertEqual(self.plan(mode='off')['reason'], 'UVHS_DFX=off')
        for key, value in [('platform', 'vu19p'), ('keep_fpgas', 'b0.f1 b0.f3'), ('slot', 'B0.F1'),
                           ('rapidwright_mode', 'on'),
                           ('pnr_gen_only', '1'), ('incr_dcp', 'parent.dcp'), ('incr_mode', 'Quick'),
                           ('pnr_fpgas', 'b0.f3'), ('skip_bitstream', '1'), ('cpu', 'kmh'), ('slr', '0'),
                           ('extra_blackboxes', 'NutShell=tile.dcp'), ('pblock_range', 'bad'), ('cache_dir', None),
                           ('module_file', 'rtl/Leaf.sv'), ('rp_cell', 'another_tile'), ('probe_tcl', 'missing'),
                           ('vivado', '/missing'), ('vivado', sys.executable)]:
            with self.subTest(key=key, value=value), patch.object(self.args, key, value):
                self.assertEqual(self.plan()['decision'], 'fallback')
                with self.assertRaises(ValueError):
                    self.plan(mode='on')

    def test_ambiguous_instances(self):
        for inst in ('', 'NutShell a(), b();', 'NutShell #(.W(f(1))) a();', 'NutShell a[1:0]();'):
            self.wrap.write_text(f'module Wrap; {inst} endmodule')
            self.assertEqual(self.plan()['decision'], 'fallback')
            self.assertRaisesRegex(ValueError, 'reachable', self.plan, mode='on')
        self.wrap.write_text('module Wrap; NutShell tile(); endmodule')
        self.top.write_text('module FpgaTop; Wrap a(), b(); endmodule')
        self.assertEqual(self.plan(rp_cell='a/tile')['decision'], 'fallback')
        self.flist.write_text(self.flist.read_text() + 'base/rtl/Unit.sv\n')
        self.assertRaisesRegex(ValueError, 'unique', self.plan, mode='on')

    def test_static_closure(self):
        # A private leaf mentioned in an unreachable sibling is still not static.
        self.top.write_text(self.top.read_text() + '\nmodule Unused; Leaf u(); endmodule')
        key = self.plan(mode='on')['shell_key']
        self.write('base/rtl/Leaf.sv', 'module Leaf; wire edited; endmodule')
        self.rp.write_text('module NutShell( /* port */ input clk ); wire internal; endmodule')
        self.assertEqual(self.plan()['shell_key'], key)
        next_core = self.root / 'next'
        shutil.copytree(self.core, next_core)
        new_flist = self.write('next.f', self.flist.read_text().replace('base/', 'next/'))
        self.assertEqual(self.plan(core_dir=next_core, filelist=new_flist)['shell_key'], key)
        for name in ('ip.v', 'base/defs.vh', 'base/rtl/Shared.sv', 'base/rtl/types.sv', 'base/inc/bits.vh',
                     'base/rtl/FpgaTop.sv'):
            path = self.root / name
            original = path.read_text()
            path.write_text(original + '\n// edit')
            self.assertNotEqual(self.plan(mode='on')['shell_key'], key, name)
            path.write_text(original)
        self.rp.write_text('module NutShell(input reset); endmodule')
        self.assertNotEqual(self.plan(mode='on')['shell_key'], key)

    def test_no_diff_include(self):
        self.write('ip.v', '`ifndef NO_DIFF\n`include "DifftestMacros.svh"\n`endif\nmodule IP; endmodule')
        self.assertRaisesRegex(ValueError, 'unresolved include DifftestMacros.svh', self.plan, mode='on')
        self.flist.write_text('+define+NO_DIFF\n' + self.flist.read_text())
        self.assertEqual(self.plan(mode='on', no_diff='1')['decision'], 'reuse')

    def test_header_instance(self):
        self.top.write_text('module FpgaTop; Wrap cpu();\n`include "static.inc"\nendmodule\n'
                            'module StaticBlock; Leaf u(); endmodule')
        self.write('base/inc/static.inc', 'StaticBlock b();')
        key = self.plan(mode='on')['shell_key']
        self.write('base/rtl/Leaf.sv', 'module Leaf; wire edited; endmodule')
        self.assertNotEqual(self.plan(mode='on')['shell_key'], key)

    def test_shared_source(self):
        self.wrap.write_text('')
        sibling = 'module Wrap; NutShell tile(); endmodule\n'
        self.rp.write_text(sibling + self.rp.read_text())
        key = self.plan(mode='on')['shell_key']
        self.rp.write_text(sibling + 'module NutShell(input clk); wire edit; endmodule')
        self.assertEqual(self.plan()['shell_key'], key)
        self.rp.write_text(self.rp.read_text().replace('NutShell tile', 'wire x; NutShell tile'))
        self.assertNotEqual(self.plan(mode='on')['shell_key'], key)
        self.execute()
        stub = (self.work / 'dfx/stub/rtl/Unit.sv').read_text()
        self.assertIn('module Wrap;', stub)
        self.assertNotIn('wire edit;', stub)

    def test_probes_and_blackboxes(self):
        probe = self.write('probe.tcl', 'set net U_CPU_TOP.cpu.tile2.x # U_CPU_TOP.cpu.tile.x')
        self.args.probe_tcl = str(probe)
        dcp = self.write('ip.dcp', 'ip')
        self.args.extra_blackboxes = f'IP={dcp}'
        key = self.plan(mode='on')['shell_key']
        probe.write_text('set net U_CPU_TOP.cpu.other')
        self.assertNotEqual(self.plan(mode='on')['shell_key'], key)
        key = self.plan()['shell_key']
        dcp.write_text('changed')
        self.assertNotEqual(self.plan(mode='on')['shell_key'], key)
        probe.write_text('set net top/cpu/tile2/x')
        self.assertEqual(self.plan(mode='on', rp_cell='top/cpu/tile')['decision'], 'reuse')
        probe.write_text('set net top/cpu/tile/x')
        self.assertRaisesRegex(ValueError, 'probes inside RP', self.plan, mode='on', rp_cell='top/cpu/tile')
        for net in ('cpu.tile', 'cpu/tile/net', 'wrapped.cpu.tile.x'):
            probe.write_text(f'set net {{top/U_CPU_TOP/{net}}}')
            self.assertRaisesRegex(ValueError, 'probes inside RP', self.plan, mode='on',
                                   rp_cell='top/U_CPU_TOP/wrapped/cpu/tile')

    def test_tool_identity(self):
        wrapper = self.write('patched_vivado_compat.sh', 'mock')
        wrapper.chmod(0o755)
        self.args.vivado = str(wrapper)
        with patch.dict(os.environ, UV_XILINX_VIVADO='/tools/2024.2', UV_ROOT='/tools/uvhs-a'):
            key = self.plan(mode='on')['shell_key']
            os.environ['UV_XILINX_VIVADO'] = '/tools/2025.1'
            self.assertNotEqual(self.plan(mode='on')['shell_key'], key)
            os.environ['UV_XILINX_VIVADO'] = '/tools/2024.2'
            os.environ['UV_ROOT'] = '/tools/uvhs-b'
            self.assertNotEqual(self.plan(mode='on')['shell_key'], key)

    def execute(self, ports='INPUT clk', fail=False):
        plan = self.plan()
        calls = []
        root = self.work / 'dfx'

        def make(cmd, check):
            target = cmd[3]
            opts = dict(item.split('=', 1) for item in cmd[4:])
            calls.append((target, opts))
            self.assertTrue(check)
            self.assertEqual(opts['FPGA_BACKEND'], 'uvhs')
            if target == 'uvhs_dfx_stub':
                self.assertFalse((root / 'stub').exists())
                self.write(root / 'stub' / opts['DFX_MODULE_FILE'], 'stub')
            elif target == 'uvhs_dfx_ooc':
                self.write(opts['DFX_OUT_PREFIX'] + '.ports', ports)
                self.write(opts['DFX_OUT_PREFIX'] + '_synth.dcp', 'ooc')
            elif target == 'uvhs_backend':
                self.write(self.work / 'backend_run.log', 'UVHS_PNR_GEN_SUCCESS\n')
                self.write(self.work / plan['slot_dir'] / 'strategy.tcl', 'setup')
            elif target == 'uvhs_dfx_parent':
                self.write(root / 'parent/rp_cell.txt', 'top/cpu/tile')
                self.write(root / 'parent/parent_routed.dcp', 'parent')
            elif target == 'uvhs_dfx_export':
                self.write(root / 'shells/static_routed.dcp', 'static')
                self.write(root / 'shells/abs_shell.dcp', 'abstract')
            elif target == 'uvhs_dfx_signoff':
                if fail:
                    raise subprocess.CalledProcessError(1, cmd)
                self.write(root / 'signoff/system/hw.dat/signed', opts['DFX_SIGNOFF_SLOTS'])

        with patch('subprocess.run', side_effect=make):
            auto.run(self.args, plan)
        self.assertEqual(len(dict(calls)), len(calls), 'repeated build stage')
        return dict(calls)

    def test_cold_signoff_failure(self):
        self.assertRaises(subprocess.CalledProcessError, self.execute, fail=True)
        self.assertFalse(self.plan(mode='on')['cache_hit'])
        self.assertFalse((self.work / 'backend_run.log').exists())

    def test_cold_warm(self):
        self.write(self.work / 'dfx/stub/old', 'stale')
        ip = self.write(self.work / 'ip.dcp', 'ip')
        self.args.extra_blackboxes = 'IP=ip.dcp'
        cold = self.execute()
        self.assertEqual(list(cold), ['uvhs_dfx_stub', 'uvhs_dfx_ooc', '_uvhs_filelist', '_uvhs_frontend_run',
                                      'uvhs_backend', 'uvhs_dfx_parent', 'uvhs_dfx_export', 'uvhs_dfx_signoff'])
        dcp = self.work / 'dfx/ooc/base_synth.dcp'
        self.assertEqual(cold['_uvhs_frontend_run']['UVHS_EXTRA_BLACKBOXES'], f'IP={ip} NutShell={dcp}')
        self.assertEqual(cold['_uvhs_filelist']['CORE_DIR'], str(self.work / 'dfx/stub'))
        self.assertEqual(cold['uvhs_backend']['UVHS_DFX'], 'off')
        self.assertEqual(cold['uvhs_backend']['UVHS_PNR_STRATEGY'], 'uv_high_fanout_explore')
        self.assertEqual(cold['uvhs_dfx_signoff']['DFX_SIGNOFF_PROJECT_DIR'], str(self.work))
        log = self.work / 'backend_run.log'
        self.assertEqual(log.read_text(), 'DFX_AUTO_PARENT_PASS\nUVHS_BACKEND_SUCCESS\n')
        plan = self.plan()
        self.assertTrue(plan['cache_hit'])
        entry = plan['entry']
        self.assertTrue((plan['cache'] / 'current').is_symlink())
        self.assertTrue(os.access(entry / plan['slot_dir'] / 'strategy.tcl', os.W_OK))
        shutil.rmtree(self.work / 'hw.dat')
        warm = self.execute()
        self.assertEqual(list(warm), ['uvhs_dfx_ooc', 'uvhs_dfx_abs', 'uvhs_dfx_signoff'])
        self.assertEqual(warm['uvhs_dfx_abs']['DFX_SLOT_DIR'], str(entry / plan['slot_dir']))
        self.assertEqual(warm['uvhs_dfx_signoff']['DFX_SIGNOFF_PROJECT_DIR'], str(entry))
        self.assertEqual((self.work / 'hw.dat/signed').read_text(), f'B0.F3={self.work}/dfx/abs')
        self.assertEqual(log.read_text(), 'DFX_AUTO_ABS_PASS\nUVHS_BACKEND_SUCCESS\n')
        self.assertRaises(subprocess.CalledProcessError, self.execute, fail=True)
        self.assertFalse(log.exists())
        self.assertTrue((self.work / 'hw.dat/signed').exists())

    def test_port_change(self):
        self.execute()
        old = self.plan()['entry']
        with patch.object(self.args, 'mode', 'on'):
            self.assertRaisesRegex(ValueError, 'RP port signature changed', self.execute, 'INPUT reset')
        self.assertFalse((self.work / 'backend_run.log').exists())
        calls = self.execute('INPUT reset')
        self.assertEqual(calls['uvhs_dfx_parent']['DFX_RM_DCP'], str(self.work / 'dfx/ooc/next_synth.dcp'))
        self.assertNotIn('uvhs_dfx_abs', calls)
        self.assertEqual((old / 'base.ports').read_text(), 'INPUT clk')
        self.assertEqual((self.plan()['entry'] / 'base.ports').read_text(), 'INPUT reset')

    def test_failed_db_install_preserves_previous(self):
        old = self.write(self.work / 'hw.dat/signed', 'previous')
        staged = self.work / 'dfx/signoff/system/hw.dat'
        staged.parent.mkdir(parents=True)
        self.assertRaises(FileNotFoundError, auto._install_db, staged, old.parent)
        self.assertEqual(old.read_text(), 'previous')

    def test_invalid_cache_and_fallback(self):
        self.execute()
        plan = self.plan()
        for name in [*auto.ARTIFACTS, 'meta.json', plan['slot_dir'] / 'strategy.tcl']:
            path = plan['entry'] / name
            data = path.read_bytes()
            path.unlink()
            self.assertFalse(self.plan(mode='on')['cache_hit'], name)
            if name in auto.ARTIFACTS:
                path.write_text('tampered')
                self.assertFalse(self.plan(mode='on')['cache_hit'], name)
            path.write_bytes(data)
        self.args.keep_fpgas = 'b0.f0 b0.f1'
        self.assertEqual(list(self.execute()), ['_uvhs_after_dfx_fallback'])
