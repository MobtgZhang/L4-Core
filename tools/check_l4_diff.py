#!/usr/bin/env python3
"""Compare ordered IPC outcomes from real Fiasco and Native guests."""
import argparse
from pathlib import Path
import re

EXPECTED = (b'L4-DIFF ipc-word request=1234 reply=5678',
            b'L4-DIFF ipc-multi request=-9:8 reply=19:2 empty=7:-7',
            b'L4-DIFF utcb mr=0:63 br=512:58 tcr=984 user-preserved',
            b'L4-DIFF ipc-send label=90 words=0',
            b'L4-DIFF receive-timeout')


def trace(path):
    lines = path.read_bytes().splitlines()
    return tuple(line.strip() for line in lines if line.startswith(b'L4-DIFF')), lines


def map_fixture(capture, fixture):
    ansi = rb'\x1b\[[0-?]*[ -/]*[@-~]'
    lines = re.sub(ansi, b'', capture.read_bytes()).splitlines()
    tagged = [line.split(b'@@ mdb:', 1)[1].rstrip() for line in lines if b'@@ mdb:' in line]
    expected = fixture.read_bytes().strip().splitlines()
    return (b'KUT TAP TEST FINISHED' in lines and b'KUT 1..1' in lines
            and b'KUT ok 1 Mapdb::test_map_util' in lines
            and not any(line.startswith(b'KUT not ok ') for line in lines)
            and b'\n'.join(tagged).strip().splitlines() == expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path)
    parser.add_argument('native', type=Path)
    parser.add_argument('--reference-map', nargs=2, type=Path, metavar=('CAPTURE', 'FIXTURE'))
    args = parser.parse_args()
    reference, reference_lines = trace(args.reference)
    native, native_lines = trace(args.native)
    if not any(b'MOE: Starting: rom/l4-core-ipc-probe' in line for line in reference_lines):
        parser.exit(1, 'L4-DIFF FAIL missing Moe probe startup\n')
    if b'BOOT TEST PASS' not in native_lines:
        parser.exit(1, 'L4-DIFF FAIL missing Native boot completion\n')
    if reference != EXPECTED or native != reference:
        parser.exit(1, f'L4-DIFF FAIL reference={reference!r}, native={native!r}\n')
    print('L4-DIFF PASS labeled call/reply, send-only IPC, UTCB layout and finite receive timeout')
    if args.reference_map:
        if not map_fixture(*args.reference_map):
            parser.exit(1, 'Fiasco MapUtil FAIL upstream mapping fixture mismatch or incomplete TAP\n')
        print('Fiasco MapUtil PASS upstream mapping fixture')


if __name__ == '__main__':
    main()
