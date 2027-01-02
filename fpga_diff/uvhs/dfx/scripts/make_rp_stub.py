#!/usr/bin/env python3
"""Copy a release with an empty ANSI module for UVHS blackbox elaboration."""

import argparse
import re
import shutil
from pathlib import Path


def mask_comments(text):
    return re.sub(r'//[^\n]*|/\*.*?\*/', lambda m: ' ' * len(m[0]), text, flags=re.S)


def extract_module_stub(text, module):
    # Ignore delimiters in comments, retaining the original header verbatim.
    code = mask_comments(text)
    decl = re.search(rf'\bmodule\s+{re.escape(module)}(?=\s|#|\()', code)
    if not decl:
        raise ValueError(f'module {module} not found')
    end = code.find(';', decl.end()) + 1
    header = code[decl.start():end]
    if not re.search(r'\)\s*;$', header) or header.count('(') != header.count(')'):
        raise ValueError(f'missing header end ");" for {module}')
    return text[decl.start():end].strip() + '\nendmodule\n'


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

    try:
        header = extract_module_stub((core / relative).read_text(), args.module)
    except ValueError as exc:
        parser.error(f'{exc} in {relative}')

    shutil.copytree(core, out)
    stub = out / relative
    stub.unlink()
    stub.write_text(header)


if __name__ == '__main__':
    main()
