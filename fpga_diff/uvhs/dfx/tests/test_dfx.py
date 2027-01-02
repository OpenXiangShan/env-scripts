import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


DFX = Path(__file__).resolve().parents[1]
FPGA_DIFF = DFX.parents[1]


class StubTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.core = root / 'release'
        self.out = root / 'stub'
        (self.core / 'rtl').mkdir(parents=True)
        self.command = [sys.executable, DFX / 'scripts/make_rp_stub.py', '--core-dir', self.core,
                        '--out-dir', self.out, '--module', 'Tile']

    def test_release_copy(self):
        header = 'module Tile #(parameter W=8) (\n  input logic [W-1:0] data, // );\n  output ready\n);'
        original = header + '\nassign ready = |data;\nendmodule\n'
        (self.core / 'rtl/Tile.sv').write_text(original)
        (self.core / 'rtl/Top.sv').write_text('module Top; endmodule')
        subprocess.run(self.command, check=True)
        self.assertEqual((self.out / 'rtl/Tile.sv').read_text(), header + '\nendmodule\n')
        self.assertEqual((self.core / 'rtl/Tile.sv').read_text(), original)
        self.assertEqual((self.out / 'rtl/Top.sv').read_text(), 'module Top; endmodule')

    def test_explicit_file(self):
        (self.core / 'unit.v').write_text('module Tile(input clk); wire x; endmodule')
        subprocess.run(self.command + ['--module-file', 'unit.v'], check=True)
        self.assertEqual((self.out / 'unit.v').read_text(), 'module Tile(input clk);\nendmodule\n')

    def test_invalid_header(self):
        for text in ('module Tile2(); endmodule', 'module Tile(input clk; Leaf u(); endmodule'):
            with self.subTest(text=text):
                (self.core / 'rtl/Tile.sv').write_text(text)
                result = subprocess.run(self.command, capture_output=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.out.exists())


class TclTests(unittest.TestCase):
    def test_complete(self):
        for path in (DFX / 'tcl').glob('*.tcl'):
            with self.subTest(path=path):
                result = subprocess.check_output(['tclsh', '/dev/stdin', path], text=True,
                                                 input='puts [info complete [read [open [lindex $argv 0]]]]')
                self.assertEqual(result.strip(), '1')

    def test_parent_populates_static_instances(self):
        parent = (DFX / 'tcl/dfx_parent.tcl').read_text()
        self.assertIn('set bitstream_dir $out/bitstream.staging\nfile mkdir $bitstream_dir\n', parent)
        populate = parent[parent.index('dfx_stage populate'):parent.index('set bb ')]
        script = f'''
source {{{DFX / 'tcl/dfx_common.tcl'}}}
set rp top/rp
array set dfx {{rp-mod Tile rm-dcp tile.dcp}}
proc dfx_stage {{label body}} {{uplevel 1 $body}}
proc get_cells args {{
    if {{[lindex $args end] ne "IS_BLACKBOX && (REF_NAME == Tile || ORIG_REF_NAME == Tile || REF_NAME == Tile_bb || ORIG_REF_NAME == Tile_bb)"}} {{
        error "unexpected blackbox filter: [lindex $args end]"
    }}
    return {{top/rp top/static_bb}}
}}
proc get_property {{key cell}} {{return $cell}}
proc read_checkpoint args {{puts $args}}
'''
        output = subprocess.check_output(['tclsh', '/dev/stdin'], input=script + populate, text=True)
        self.assertEqual(output.splitlines(), ['-cell top/rp tile.dcp', '-cell top/static_bb tile.dcp'])

    def test_parent_publish_with_preopt_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'parent'
            script = f'''
source {{{DFX / 'tcl/dfx_common.tcl'}}}
set argv [list --out-dir {{{out}}} --slot-dir {{{tmp}}} --skip-bitstream 1]
proc set_param args {{}}
proc write_checkpoint {{flag path}} {{close [open $path w]}}
dfx_parse {{out-dir slot-dir}} {{skip-bitstream 0}}
dfx_reset_outputs $dfx(out-dir) parent_routed.dcp
set bitstream_dir $dfx(out-dir)/bitstream.staging
file mkdir $bitstream_dir
close [open $bitstream_dir/pnr_drc_ipchk.rpt w]
dfx_write_v1_outputs parent_routed.dcp
'''
            subprocess.run(['tclsh', '/dev/stdin'], input=script, text=True, check=True)
            self.assertTrue((out / 'bitstream/pnr_drc_ipchk.rpt').is_file())
            self.assertTrue((out / 'bitstream/pnr_routed.dcp').is_file())
            self.assertTrue((out / 'parent_routed.dcp').is_file())
            self.assertFalse((out / 'bitstream.staging').exists())

    def test_reassembly_gates(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'rp_cell.txt').write_text('top/rp')
            out = root / 'child'
            out.mkdir()
            pdi = out / 'bitstream/pnr.pdi'
            script = '''
lassign $argv entry fail_verify
set argv {--parent-dir . --shell-dir . --slot-dir . --out-dir child}
proc set_param args {}
proc open_checkpoint args {
    if {[pwd] ne $::dfx(out-dir)} {error "wrong working directory"}
}
proc read_checkpoint {flag cell mode dcp} {
    if {$cell ne "top/rp" || $mode ne "-strict"} {error "expected strict RP insertion"}
}
proc report_route_status {flag path} {file copy -force status $path}
proc report_timing_summary args {}
proc get_timing_paths args {return {}}
proc close_design {} {set ::closed 1}
proc pr_verify {flag parent child} {
    if {$flag ne "-full_check" || !$::closed} {error "design still open"}
    if {[file exists bitstream] || ![file exists bitstream.staging/pnr.pdi]} {error "early publish"}
    if {$::fail_verify} {error "verification failed"}
}
proc write_checkpoint {flag path} {close [open $path w]}
proc report_drc args {}
proc get_drc_violations args {return {}}
proc write_device_image args {
    set pdi [lindex $args end]
    file copy status $pdi
    file copy status [file rootname $pdi].ll
}
namespace eval preRuntimedb {
    proc dump_io path {file copy status $path}
    proc dump_coord path {file copy status $path}
}
source $entry
'''
            for routed, errors, message in [('1,233', 0, 'Incomplete'), ('1,234', 1, 'Incomplete'),
                                             ('1,234', 0, 'verification failed'), ('1,234', 0, None)]:
                with self.subTest(routed=routed, errors=errors, message=message):
                    pdi.parent.mkdir(exist_ok=True)
                    pdi.write_text('stale')
                    (out / 'child_routed.dcp').touch()
                    (out / 'status').write_text(f'# of routable nets.... : 1,234\n# of fully routed nets.... : {routed}\n'
                                                f'# of nets with routing errors.... : {errors}\n')
                    result = subprocess.run(['tclsh', '/dev/stdin', DFX / 'tcl/dfx_child_abs_reassemble.tcl',
                                             str(int(message == 'verification failed'))],
                                            cwd=root, input=script, text=True, capture_output=True)
                    if message:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(message, result.stderr)
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertIn('DFX_ROUTE routed=1234', result.stdout)
                        self.assertIn('DFX_STAGE verify', result.stdout)
                    self.assertEqual(pdi.exists(), message is None)
                    self.assertEqual((out / 'child_routed.dcp').exists(), message is None)
                    self.assertFalse((out / 'bitstream.staging').exists())


class MakeTests(unittest.TestCase):
    def dry_run(self, *args):
        return subprocess.check_output(['make', '-n', '--no-print-directory', *args],
                                       cwd=FPGA_DIFF, text=True)

    def test_targets(self):
        stages = ['stub', 'ooc', 'parent', 'export', 'abs', 'locked', 'signoff']
        output = self.dry_run(*(f'uvhs_dfx_{stage}' for stage in stages), 'UVHS_PLATFORM=VP1902',
                              'DFX_RP_MOD=Tile', 'CORE_DIR=release', 'DFX_ROOT=build',
                              'DFX_VIVADO=bin/tool', 'DFX_PBLOCK_RANGE=CLOCKREGION_S1X2Y1:CLOCKREGION_S1X5Y2')
        for token in ('make_rp_stub.py', '--module "Tile"', '--top "Tile"', 'ooc_synth_rp.tcl',
                      'dfx_parent.tcl', 'Tile_synth.dcp', 'B0/F3/vivado/Rundir/Strategy_uv_high_fanout_explore',
                      '--mode static', '--mode abstract', 'dfx_child_locked.tcl', '--pr-verify "1"',
                      'cd "build/abs/rp" &&', f'"{FPGA_DIFF}/bin/tool" -mode batch',
                      f'VIVADO_BIN="{FPGA_DIFF}/bin/tool"', 'run_signoff.sh', '--platform V1',
                      '--slot "B0.F3=build/abs"'):
            self.assertIn(token, output)
        self.assertLess(output.index('dfx_child_abs_pnr.tcl'), output.index('dfx_child_abs_reassemble.tcl'))

    def test_missing_root(self):
        env = os.environ.copy()
        env.pop('CPU', None)
        env.pop('DFX_ROOT', None)
        result = subprocess.run(['make', 'uvhs_dfx_stub'], cwd=FPGA_DIFF, env=env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn('ERROR: set CPU or DFX_ROOT', result.stderr)

    def test_default_uvhs(self):
        output = self.dry_run('uvhs', 'CPU=nutshell', 'UVHS_DDR_AXI_WIDTH=64')
        self.assertIn('UVHS_PLATFORM="VU19P"', output)
        self.assertIn('auto_reuse.py" run --mode "auto"', output)
        self.assertNotIn('/uvhs/dfx/', output)

    def test_dfx_dispatch(self):
        flags = ['CPU=nutshell', 'UVHS_DDR_AXI_WIDTH=64', 'UVHS_PLATFORM=VP1902', 'DIFFTEST_HOSTIF=GBUS']
        for target, command in [('uvhs', 'run'), ('uvhs_dfx_plan', 'plan')]:
            output = self.dry_run(target, *flags)
            self.assertIn(f'auto_dfx.py" {command} --mode "auto"', output)
            self.assertNotIn('auto_reuse.py', output)
            self.assertIn('--slr ""', output)
        output = self.dry_run('uvhs_dfx_plan', *flags, 'UVHS_RAPIDWRIGHT=on', 'DFX_SLR=2',
                              'UVHS_LUT_FILL_RATE=70', 'UVHS_LUT6_FILL_RATE=35')
        for token in ('--rapidwright-mode "on"', '--slr "2"', '--lut-fill-rate "70"', '--lut6-fill-rate "35"'):
            self.assertIn(token, output)
        output = self.dry_run('_uvhs_filelist', *flags, 'FPGA_BACKEND=uvhs')
        self.assertIn('update_core_flist.sh', output)
        self.assertNotIn('prepare_ip.sh', output)
        for flag in ('UVHS_DFX=off', 'UVHS_RAPIDWRIGHT=on'):
            output = self.dry_run('uvhs', *flags, flag)
            self.assertNotIn('auto_dfx.py', output)
            self.assertIn('auto_reuse.py', output)
        output = self.dry_run('uvhs', *flags, 'UVHS_PNR_GEN_ONLY=1')
        self.assertIn('UVHS_PNR_GEN_SUCCESS', output)
        self.assertNotIn('auto_dfx.py', output)
        for mode, token in [('auto', 'auto_reuse.py'), ('off', 'frontend_run.tcl')]:
            output = self.dry_run('_uvhs_after_dfx_fallback', *flags, 'FPGA_BACKEND=uvhs', f'UVHS_RAPIDWRIGHT={mode}')
            self.assertIn(token, output)
            self.assertNotIn('update_core_flist.sh', output)

    def test_dfx_guards(self):
        for flags, error in [(['UVHS_DFX=on off'], 'must be auto, on, or off'),
                             (['UVHS_DFX=on'], 'requires UVHS_PLATFORM=VP1902'),
                             (['UVHS_PLATFORM=VP1902', 'UVHS_DFX=on', 'UVHS_PNR_GEN_ONLY=1'],
                              'conflicts with UVHS_PNR_GEN_ONLY=1'),
                             (['UVHS_PLATFORM=VP1902', 'UVHS_DFX=on', 'UVHS_RAPIDWRIGHT=on'],
                              'conflicts with UVHS_RAPIDWRIGHT=on')]:
            result = subprocess.run(['make', '-n', 'uvhs', *flags], cwd=FPGA_DIFF, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('UVHS_DFX', result.stderr)
            self.assertIn(error, result.stderr)


if __name__ == '__main__':
    unittest.main()
