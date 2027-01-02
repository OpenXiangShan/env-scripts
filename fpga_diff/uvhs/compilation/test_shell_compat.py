import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name('shell_compat.sh')


def pair(old, new, pin=0):
    mmcm = 'uvw_system_bus_box/clk_wiz/inst/MMCME5_inst'
    return (f'create_generated_clock -name {old} -source [get_pins {mmcm}/CLKIN1] '
            f'-multiply_by 2 [get_pins {mmcm}/CLKOUT{pin}]\n'
            f'set_propagated_clock [get_clocks {new}]\n')


class SignoffTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.udc = self.root / 'cstr/FPGA_filtered.udc'
        self.udc.parent.mkdir()
        self.clock_map = self.root / 'cstr.tcl'
        self.clock_map.touch()

    def patch(self):
        return subprocess.check_output(['bash', SCRIPT, 'patch-signoff', self.root], text=True)

    def test_v1_clocks(self):
        names = [f'clkout{i}_primitive{suffix}' for suffix in ('', '_1') for i in range(3)]
        self.udc.write_text(''.join(pair(name, f'bus_clk{i}', i % 3) for i, name in enumerate(names)))
        expected = ''.join(pair(f'bus_clk{i}', f'bus_clk{i}', i % 3) for i in range(6))
        self.assertIn('V1 clocks=6', self.patch())
        self.assertEqual(self.udc.read_text(), expected)
        self.assertIn('V1 clocks=0', self.patch())
        self.assertEqual(self.udc.read_text(), expected)

    def test_wrapped_clocks(self):
        self.udc.write_text(pair('clkout0_primitive', '{bus_clk0}') +
                            pair('clkout1_primitive', '"bus_clk1"') +
                            pair('clkout2_primitive', 'bus_clk0'))
        self.assertIn('V1 clocks=2', self.patch())
        self.assertEqual(self.udc.read_text(), pair('bus_clk0', '{bus_clk0}') +
                         pair('bus_clk1', '"bus_clk1"') + pair('clkout2_primitive', 'bus_clk0'))

    def test_ambiguous_or_unrelated_clocks(self):
        text = (pair('clkout0_primitive', 'used') + 'get_clocks {clkout0_primitive}\n' +
                pair('clkout1_primitive', 'primary') + 'create_clock -period 5 -name primary clk\n' +
                pair('clkout2_primitive', 'derived') + 'create_generated_clock -name derived pin\n' +
                pair('clkout3_primitive', 'other').replace('uvw_system_bus_box', 'dut') +
                pair('clkout6_primitive', 'other_pin').replace('MMCME5_inst/CLKOUT0', 'PLL/CLKOUT0') +
                pair('clkout7_primitive', '{primary}') + pair('clkout8_primitive', 'bus_*') +
                pair('clkout9_primitive', 'bus_?') + pair('clkout10_primitive', '{bus clk}') +
                pair('clkout11_primitive', '{bus_clk"') +
                pair('clkout4_primitive', 'late').replace('\nset_', '\n\nset_') +
                pair('user_clock', 'custom') + pair('clkout5_primitive', 'clkout5_primitive'))
        self.udc.write_text(text)
        self.assertIn('V1 clocks=0', self.patch())
        self.assertEqual(self.udc.read_text(), text)

    def test_ddr_alias_and_reset_path(self):
        master = 'create_generated_clock -name mig_clk [get_pins mig/CLKOUT0]\n'
        self.clock_map.write_text('{DDR_UI_CLK DDR_UI_CLK}\n')
        self.udc.write_text(master + 'create_generated_clock -name DDR_UI_CLK '
                            '-master_clock [get_clocks mig_clk] [get_pins mig/ddr4ip_ddr4_user_clk]\n'
                            'set_multicycle_path -setup -reset_path -from a -to b 3\n')
        self.assertIn('DDR aliases=1, reset paths=1', self.patch())
        self.assertEqual(self.clock_map.read_text(), '{DDR_UI_CLK mig_clk}\n')
        self.assertEqual(self.udc.read_text(), master +
                         'set_multicycle_path -setup -from a -to b -path_multiplier 3\n')


if __name__ == '__main__':
    unittest.main()
