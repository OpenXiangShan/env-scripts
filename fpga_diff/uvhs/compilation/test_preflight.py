import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
SCRIPT = HERE / 'preflight.sh'
VP = dict(UVHS_PLATFORM='VP1902', DIFFTEST_HOSTIF='GBUS')


class PreflightTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=HERE)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for device in ('U2.2', 'V1'):
            (self.root / 'platform' / device).mkdir(parents=True)
        self.env = dict(PATH=f'{self.bin}:{os.defpath}', TMPDIR=self.root, UV_ROOT=self.root,
                        UV_LICENSE='8273@license.example', UVHS_PREFLIGHT_MODE='runtime')
        for exe in ('uv_shell', 'uvhs2_shell', 'uv_shell_exec', 'ssh'):
            self.mock(exe, 'exit 99')

    def mock(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/bash\nset -eu\n' + body + '\n')
        path.chmod(0o755)

    def check(self, error=None, make=False, **settings):
        cmd = ['make', '-C', 'fpga_diff', 'uvhs_preflight'] if make else [SCRIPT]
        result = subprocess.run(cmd, cwd=HERE.parents[2], env={**self.env, **settings},
                                text=True, capture_output=True)
        if error is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stderr)

    def test_runtime_and_platform(self):
        self.check(make=True, UVHS_PNR_INCR_DCP='absent', UVHS_PROBE_TCL='absent',
                   UVHS_PREFLIGHT_MIN_FREE_GB='0')
        self.check('VP1902 does not support XDMA', UVHS_PLATFORM='VP1902')
        for key, value in [('UVHS_PREFLIGHT_MODE', 'other'), ('UVHS_PLATFORM', 'other'),
                           ('DIFFTEST_HOSTIF', 'other'), ('NO_DIFF', '2'),
                           ('UVHS_SHELL_BIN', 'uvhs2_shell'), ('UVHS_PREFLIGHT_MIN_FREE_GB', '-1')]:
            with self.subTest(key=key):
                self.check(key, **{key: value})
        (self.bin / 'uvhs2_shell').unlink()
        self.check('uvhs2_shell', **VP)
        (self.root / 'platform/U2.2').rmdir()
        self.check('U2.2')

    def test_license_list(self):
        lic = self.root / 'license file'
        lic.write_text('license')
        self.check(UV_LICENSE=f'{lic}:8273@license.example')
        lic.write_text('')
        for value in ('', '8273@', 'port@license.example', '8273@license.example/bad',
                      '8273@license.example:', ':8273@license.example', '1@a::2@b',
                      str(lic), str(self.root)):
            with self.subTest(value=value):
                self.check('UV_LICENSE', UV_LICENSE=value)

    def test_vp1902_resources(self):
        self.check(**VP, UVHS_KEEP_FPGAS=' b0.f3,,\t b0.f2,', UVHS_VP1902_GLOBAL_CLOCKS='0,1  , ,\t30,31,,')
        self.check(**VP, UVHS_KEEP_FPGAS='B0.F3')
        self.check(**VP, UVHS_KEEP_FPGAS='b1.f0')
        self.check(**VP, NO_DIFF='1', UVHS_VP1902_GLOBAL_CLOCKS='1 2 3')
        for keep in ('', 'b0.f3 b0.f3', 'b0.f1,b0.f2', 'b0.f0 b0.f2 b0.f3', 'b0xf2', 'b0.f'):
            with self.subTest(keep=keep):
                self.check('UVHS_KEEP_FPGAS', **VP, UVHS_KEEP_FPGAS=keep)
        for clocks in ('', '1 2 3', '1 2 3 32', '1 2 3 2', '1 2 3 -1', 'a 2 3 4'):
            with self.subTest(clocks=clocks):
                self.check('clock' if clocks == '1 2 3 2' else 'GLOBAL_CLOCKS',
                           **VP, UVHS_VP1902_GLOBAL_CLOCKS=clocks)

    def test_only_compile_requires_tclsh(self):
        for tool in ('bash', 'dirname', 'python3', 'gzip', 'sha256sum'):
            (self.bin / tool).symlink_to(shutil.which(tool))
        self.env.update(PATH=self.bin, UVHS_PREFLIGHT_MIN_FREE_GB='0')
        self.check()
        self.check('command not found: tclsh', UVHS_PREFLIGHT_MODE='compile')

    def test_make_compile_defaults(self):
        del self.env['UVHS_PREFLIGHT_MODE']
        self.env.update(CPU='kmh', CORE_DIR=self.root, UVHS_TEMPLATE_DIR=self.root,
                        UVHS_UVW_AXI4_TO_DDR4_SRC=self.root, UVHS_PREFLIGHT_MIN_FREE_GB='0')
        self.check('UV_XILINX_VIVADO', make=True)
        self.env['UV_XILINX_VIVADO'] = self.root
        self.mock('vivado', 'exit 99')
        (self.root / 'Makefile').touch()
        (self.root / 'script').mkdir()
        (self.root / 'script/1B_4F_HGC_assemble.tcl').touch()
        self.check(make=True)
        self.check('incremental DCP', make=True, UVHS_PNR_INCR_DCP='absent')
        self.check('absent.tcl', make=True, UVHS_PROBE_TCL='absent.tcl')
        self.check('generalBD.v', make=True, **VP)
        self.check(make=True, **VP, NO_DIFF='1', UVHS_KEEP_FPGAS='b0.f2,b0.f3',
                   UVHS_VP1902_GLOBAL_CLOCKS='12,13,14')
        del self.env['UVHS_PREFLIGHT_MIN_FREE_GB']
        self.mock('df', 'echo header; echo "fs 20971520 1 20971519 0% /"')
        self.check('20 GiB', make=True)

    def test_disk_checks_every_nearest_directory(self):
        self.mock('df', '''[[ $1 == -Pk && -d $2 ]]
echo "$2" >> "$UV_ROOT/paths"
echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'
echo "fs 10000000 0 $FREE_KB 0% $2"''')
        self.env.update(UVHS_STAGE_DIR=self.root / 'stage/a', UVHS_WORK_DIR=self.bin / 'out',
                        FPGA_BIT_ARTIFACT_DIR=self.root / 'platform/new')
        self.check('5 GiB', UVHS_PREFLIGHT_MIN_FREE_GB='', FREE_KB=str(5 * 1048576 - 1))
        log = self.root / 'paths'
        log.unlink()
        self.check(FREE_KB=str(5 * 1048576))
        self.check(UVHS_PREFLIGHT_MIN_FREE_GB='0')
        self.assertCountEqual(log.read_text().splitlines(),
                              map(str, [self.root, self.bin, self.root / 'platform']))

    def test_read_only_slot_query(self):
        for shell in ('uv_shell', 'uvhs2_shell'):
            self.mock(shell, '''echo "$*" > "$UV_ROOT/args"
echo "$UV_LICENSE" > "$UV_ROOT/license_arg"
cat "${!#}" > "$UV_ROOT/query"
cat "$UV_ROOT/slots"''')
        self.mock('ssh', '''echo "$*" > "$UV_ROOT/ssh"
shift 5
unset UV_ROOT UV_LICENSE
exec bash -c "$*"''')
        self.env.update(UVHS_PREFLIGHT_CHECK_RUNTIME='1', UVHS_KEEP_FPGAS='b0.f2,, b0.f3')
        slots = self.root / 'slots'
        slots.write_text('0 board B0.F2 ok link down false\n1 board b0.F3 ok Link DOWN False\n')
        license_file = self.root / 'license file'
        license_file.write_text('license')
        self.check(**VP, FPGA_RUNTIME='runtime.example', UV_LICENSE=license_file)
        self.assertEqual((self.root / 'license_arg').read_text().strip(), str(license_file))
        self.assertIn('runtime.example', (self.root / 'ssh').read_text())
        self.assertEqual((self.root / 'query').read_text().splitlines(),
                         ['query -fpgas -all', 'exit 0'])
        self.assertRegex((self.root / 'args').read_text(), r'^-t runtime -device V1 -work .+ -script ')
        slots.write_text('0 board B0.F2 ok link down false\n1 board B0.F3 ok link up false\n')
        self.check('occupied', **VP)
        self.check('duplicate runtime target', UVHS_RUNTIME_TO='B0.F2,b0.f2')
        self.check(UVHS_RUNTIME_TO='B0.F2')
        self.assertEqual((self.root / 'query').read_text().splitlines(),
                         ['query -fpgas -all', 'exit 0'])
        self.assertRegex((self.root / 'args').read_text(), r'^-rt_shell -workdir .+ -script ')
        slots.write_text('0 board B0.F2 B0.F3 link down false\n')
        self.check('b0.f3 not found', **VP)

    def test_async_soc_preflight(self):
        self.env['UVHS_PREFLIGHT_MIN_FREE_GB'] = '0'
        self.check(make=True, UVHS_ASYNC_SOC='1', UVHS_TMCLK_CPU_RATIO='50')
        self.check('UVHS_ASYNC_SOC must be 0 or 1', UVHS_ASYNC_SOC='2')
        for bad in ('0', 'abc', '2147483648'):
            with self.subTest(ratio=bad):
                self.check('UVHS_TMCLK_CPU_RATIO', UVHS_TMCLK_CPU_RATIO=bad)
        self.check('requires UVHS_PLATFORM=VU19P', UVHS_ASYNC_SOC='1', **VP)
        self.check('requires UVHS_PLATFORM=VU19P', UVHS_ASYNC_SOC='1', DIFFTEST_HOSTIF='GBUS')
        self.check('requires UVHS_PLATFORM=VU19P', UVHS_ASYNC_SOC='1', NO_DIFF='1')
        self.check('does not support UVHS_RAPIDWRIGHT=on', make=True,
                   UVHS_ASYNC_SOC='1', UVHS_RAPIDWRIGHT='on')
