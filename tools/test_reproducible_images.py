#!/usr/bin/env python3
"""Compare two builds and their packaged disk images byte for byte via SHA-256."""
import argparse
import hashlib

from build import build, ROOT, TARGETS
from qemu import data_image, image


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def snapshot(arch):
    build(arch)
    output = ROOT/'build'/arch
    paths = (output/'manifest.json', image(arch), data_image(arch))
    return {path.name: digest(path) for path in paths}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('arch', choices=[*TARGETS, 'all'], default='x86_64', nargs='?')
    options = parser.parse_args()
    for arch in TARGETS if options.arch == 'all' else [options.arch]:
        first = snapshot(arch)
        second = snapshot(arch)
        changed = [name for name in first if first[name] != second[name]]
        if changed:
            raise SystemExit(f'REPRODUCIBILITY FAIL {arch}: {", ".join(changed)}')
        print(f'REPRODUCIBILITY PASS {arch}', flush=True)
