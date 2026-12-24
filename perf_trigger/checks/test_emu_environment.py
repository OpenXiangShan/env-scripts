"""Generic environment transport tests; no node connections or EMU launches."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from modules import types
from modules.server import Server


class EnvironmentTest(unittest.TestCase):
    def parser(self):
        self.assertTrue(hasattr(types, 'parse_emu_environment'), 'generic --emu-env parser is missing')
        return types.parse_emu_environment

    def test_assignment_splits_only_first_equals(self):
        parse = self.parser()
        self.assertEqual(parse('KEY=a=b'), ('KEY', 'a=b'))
        self.assertEqual(parse('EMPTY='), ('EMPTY', ''))

    def test_invalid_names_and_nul_are_rejected(self):
        parse = self.parser()
        for value in ['NO_EQUALS', '=x', '1KEY=x', 'KEY-NAME=x', 'A B=x', 'OK=x\0y']:
            with self.assertRaises(ValueError):
                parse(value)

    def test_default_environment_is_per_configuration(self):
        a = types.EmuConfig(0, 10, 4)
        b = types.EmuConfig(0, 10, 4)
        self.assertTrue(hasattr(a, 'environment'), 'EmuConfig.environment is missing')
        a.environment['KEY'] = 'one'
        self.assertEqual(b.environment, {})

    def command(self, environment):
        config = types.EmuConfig(0, 10, 4, with_numactl=False)
        self.assertTrue(hasattr(config, 'environment'), 'EmuConfig.environment is missing')
        config.environment = environment
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            gcpt = SimpleNamespace(result_path=root, stdout_path=root/'stdout', stderr_path=root/'stderr',
                                   bin_path=root/'input.zstd')
            server = Server('test-host', Path('/bin/true'), Mock())
            server.run = Mock(return_value=SimpleNamespace(stdin=None))
            server.run_gcpt(gcpt, config, types.FreeCoreInfo(True, 0, 4, 7, 16))
            command = server.run.call_args.args[0]
            self.assertTrue(server.run.call_args.kwargs['stop_on_disconnect'])
            self.assertEqual(server.pending_task[0].command, tuple(command))
            return command

    def test_empty_environment_keeps_original_command(self):
        self.assertEqual(self.command({})[0], '/bin/true')

    def test_gsim_variables_are_explicit_remote_arguments(self):
        command = self.command({'GSIM_MT_EXECUTOR': 'dense', 'GSIM_THREADS': '4'})
        self.assertEqual(command[:3], ['env', 'GSIM_MT_EXECUTOR=dense', 'GSIM_THREADS=4'])

    def test_shell_metacharacters_remain_literal_values(self):
        with tempfile.TemporaryDirectory() as t:
            marker = Path(t)/'must-not-exist'
            value = f"spaces ' quotes; $(touch {marker})\nline=two"
            command = self.command({'VALUE': value})
            # SSH concatenates command words for the remote shell. Exercise that
            # exact boundary rather than passing a local subprocess environment.
            code = "import os,json;print(json.dumps(os.environ['VALUE']))"
            import shlex
            shell = ' '.join(command[:2]) + ' ' + shlex.join([sys.executable, '-c', code])
            p = subprocess.run(['sh', '-c', shell], capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(p.stdout), value)
            self.assertFalse(marker.exists())

    def test_cli_exposes_repeatable_emu_env(self):
        p = subprocess.run([sys.executable, str(ROOT/'main.py'), '--help'], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn('--emu-env', p.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
