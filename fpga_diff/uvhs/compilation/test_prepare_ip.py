import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile


HERE = Path(__file__).resolve().parent
FPGA = HERE.parents[1]


class IpCacheTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=HERE.parent)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.origin = self.root / 'fpga_diff'
        self.work = self.root / 'work'
        self.stamp = self.work / '.uvhs_ip_config'
        self.dcp = self.work / 'rtl/soc/AXI_bridge.dcp'
        self.stub = self.work / 'rtl/stubs/xdma_ep.v'
        self.env = dict(PATH=os.defpath, TMPDIR=self.root, UV_ROOT=self.root,
                        UV_XILINX_VIVADO=self.root)
        for folder in ('uvhs/compilation', 'uvhs/platforms', 'uvhs/ip', 'src/tcl/common'):
            shutil.copytree(FPGA / folder, self.origin / folder)
        self.script = self.origin / 'uvhs/compilation/prepare_ip.sh'

        # Supply a real ZIP, DDR package and tiny stand-ins for the two vendor tools.
        with zipfile.ZipFile(self.root / 'uvw_axi4_to_ddr4.dcp', 'w') as archive:
            archive.writestr('design.edf', 'sample-content')
        (self.root / 'uvw_axi4_to_ddr4_Stub.v').write_text(
            'input [63:0] ddr4ip_dut_axi_wdata;\noutput [63:0] ddr4ip_dut_axi_rdata;\n')
        (self.root / 'uvw_axi4_to_ddr4_pblock.tcl').write_text('# DDR\n')
        vivado = self.root / 'bin/vivado'
        vivado.parent.mkdir()
        vivado.write_text('''#!/bin/bash
set -eu
while [[ $1 != --out_dir ]]; do shift; done
echo "$*" > "$UV_ROOT/args"
mkdir -p "$2/rtl"/{soc,stubs,device/pcie} "$2/vivado_ip_export"
cd "$2/rtl"
for ip in soc/AXI_bridge soc/blk_mem_gen_0 device/pcie/xdma_ep; do
  cp "$UV_ROOT/uvw_axi4_to_ddr4.dcp" "$ip.dcp"
  echo stub > "stubs/${ip##*/}.v"
done
echo 'input [63:0] UVHS_FLASH_AXI_wdata; output [63:0] UVHS_FLASH_AXI_rdata;' > stubs/AXI_bridge.v
if [[ ${CORRUPT_EXPORT:-0} == 1 ]]; then echo broken > soc/AXI_bridge.dcp; fi
''')
        vivado.chmod(0o755)
        vendor = self.root / 'platform/U2.2/Prototype/ips/uvw_gbus.3.1'
        vendor.mkdir(parents=True)
        (vendor / 'uvw_axi3_generalbus.json').write_text('{}')
        (vendor / 'gen_generalbus_ip.py').write_text('''import os, shutil
from pathlib import Path
# runme shebang: #!/bin/tcsh
out = Path('uvw_general_bus')
out.mkdir()
f_dcp_in = Path(os.environ['UV_ROOT']) / 'uvw_axi4_to_ddr4.dcp'
f_dcp_out = out / 'uvw_general_bus.dcp'
shutil.copy2(f_dcp_in, f_dcp_out)
(out / 'uvw_general_bus_Stub.v').write_text('output [63:0] dut_axi_wdata; input [63:0] dut_axi_rdata;')
''')

    def prepare(self, *, check=False, force='0', error=None, **env):
        cmd = [self.script] + (['--check-stamp'] if check else [])
        cmd += [self.origin, self.work, self.root, '1', force, self.root, '64', '0']
        result = subprocess.run(cmd, cwd=self.root, env={**self.env, **env},
                                capture_output=True, text=True)
        if error is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(error, result.stderr)
            if check:
                self.assertIn('UVHS_EXPORT_IP_FORCE=1', result.stderr)
        return result.stderr

    def test_check_rejects_corrupt_archives(self):
        self.prepare()
        self.prepare(check=True)
        data = self.dcp.read_bytes()
        for contents, reason in [(b'', 'empty'), (data[:20], 'zip file'), (b'not zip', 'header'),
                                 (data.replace(b'sample', b'broken'), 'design.edf')]:
            with self.subTest(reason=reason):
                self.dcp.write_bytes(contents)
                message = self.prepare(check=True, error=str(self.dcp))
                self.assertIn(reason, message)
                self.assertTrue(self.stamp.exists())
        self.dcp.unlink()
        self.prepare(check=True, error=str(self.dcp))

    def test_missing_and_empty_stubs(self):
        self.prepare()
        self.stub.unlink()
        self.prepare(check=True, error=str(self.stub))
        self.stub.touch()
        self.prepare(check=True, error='empty file')

    def test_hash_and_force_recovery(self):
        self.prepare()
        stamp = self.stamp.read_text()
        self.assertRegex(stamp, r'source_sha256=[0-9a-f]{64}\n')
        (self.origin / 'uvhs/ip/gbus/gbus_clk_wiz.tcl').write_text('# unused')
        self.prepare(check=True)
        (self.origin / 'src/tcl/common/xdma_ep.tcl').write_text('# changed')
        self.prepare(check=True, error='source_sha256')
        self.assertTrue(self.stamp.exists())
        self.prepare(check=True, force='1')
        self.assertTrue(self.stamp.exists())
        self.prepare(force='1')
        self.assertIn('--force', (self.root / 'args').read_text())
        self.assertNotEqual(stamp, self.stamp.read_text())
        self.prepare(check=True)

    def test_hash_follows_board_exports(self):
        board = self.origin / 'uvhs/platforms/vu19p/board.tcl'
        script = self.origin / 'src/tcl/common/custom_host.tcl'
        script.write_text('# custom host\n')
        board.write_text(board.read_text().replace('xdma_ep.tcl', script.name))
        self.prepare()
        original = board.read_text()
        board.write_text(original + '\n# board edit\n')
        self.prepare(check=True, error='source_sha256')
        board.write_text(original)
        self.prepare(check=True)
        script.write_text('# host edit\n')
        self.prepare(check=True, error='source_sha256')

    def test_stray_dcp_and_force_regeneration(self):
        self.dcp.parent.mkdir(parents=True)
        stray = self.dcp.with_name('orphan.dcp')
        stray.write_bytes(b'stale')
        self.prepare(check=True, error=str(stray))
        self.assertTrue(stray.exists())
        self.prepare(force='1')
        self.assertIn('--force', (self.root / 'args').read_text())
        self.assertEqual(stray.read_bytes(), b'stale')
        self.prepare(check=True)
        self.dcp.write_bytes(b'broken')
        self.prepare(error=str(self.dcp))
        self.prepare(force='1')
        self.prepare(check=True)

    def test_invalid_generalbus_is_rebuilt(self):
        self.prepare()
        cached = self.work / 'ip-gen/generalbus_64/uvw_general_bus/uvw_general_bus.dcp'
        cached.write_bytes(b'PK\x03\x04truncated')
        self.prepare()
        self.assertTrue(zipfile.is_zipfile(cached))
        self.prepare(check=True)

    def test_invalid_export_is_not_stamped(self):
        self.prepare()
        self.assertTrue(self.stamp.exists())
        self.prepare(error=str(self.dcp), CORRUPT_EXPORT='1')
        self.assertFalse(self.stamp.exists())

    def test_tcl_validators_and_reuse(self):
        source = self.script.with_name('export_vivado_ip.tcl').read_text()
        helpers = source[source.index('proc is_valid_dcp_file'):source.index('proc run_and_copy_dcp')]
        result = subprocess.run(['tclsh', '/dev/stdin'], cwd=self.root, text=True, capture_output=True,
                                input=helpers + r'''
set dcp uvw_axi4_to_ddr4.dcp
set stub uvw_axi4_to_ddr4_Stub.v
if {![reuse_cached_ip 0 $dcp $stub]} { error "rejected valid pair" }
close [open $stub w]
if {[reuse_cached_ip 0 $dcp $stub]} { error "accepted empty stub" }
if {[file exists $dcp] || [file exists $stub]} { error "left stale pair" }
foreach data {{} PK wrong} {
    set fd [open $dcp wb]
    puts -nonewline $fd $data
    close $fd
    if {[is_valid_dcp_file $dcp]} { error "accepted bad magic" }
}
if {[is_valid_stub_file $stub] || [is_valid_dcp_file missing]} { error "accepted missing file" }
''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('WARNING', result.stdout)
