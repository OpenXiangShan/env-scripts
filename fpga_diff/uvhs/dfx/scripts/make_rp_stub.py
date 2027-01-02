#!/usr/bin/env python3
"""Copy a release with an empty ANSI module for UVHS blackbox elaboration."""

import argparse
import re
import shutil
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core-dir', type=Path, required=True)
    parser.add_argument('--out-dir', type=Path, required=True)
    parser.add_argument('--module', required=True)
    parser.add_argument('--module-file', type=Path, help='path relative to the release')
    args = parser.parse_args()

    core = args.core_dir.resolve()
    out = args.out_dir.resolve()
    if core == out or core in out.parents:
        parser.error('--out-dir must be outside the input release')
    relative = args.module_file or Path('rtl', args.module + '.sv')
    if relative.is_absolute() or '..' in relative.parts:
        parser.error('--module-file must be relative to --core-dir')

    # Ignore delimiters in comments, retaining the original header verbatim.
    text = (core / relative).read_text()
    code = re.sub(r'//[^\n]*|/\*.*?\*/', lambda m: ' ' * len(m[0]), text, flags=re.S)
    decl = re.search(rf'(?m)^[ \t]*module\s+{re.escape(args.module)}(?=\s|#|\()', code)
    if not decl:
        parser.error(f'module {args.module} not found in {relative}')
    end = code.find(';', decl.end()) + 1
    header = code[decl.start():end]
    if not re.search(r'\)\s*;$', header) or header.count('(') != header.count(')'):
        parser.error(f'missing header end ");" for {args.module}')

    shutil.copytree(core, out)
    stub = out / relative
    stub.unlink()
    stub.write_text(text[decl.start():end].strip() + '\nendmodule\n')


if __name__ == '__main__':
    main()
