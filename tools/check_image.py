#!/usr/bin/env python3
"""Fail build on architecture mismatch, unresolved symbols, bad PE entry or runtime imports."""
from pathlib import Path
import struct
import subprocess
import sys
from targets import TARGETS

def check(kernel, efi, arch):
    target = TARGETS[arch]
    machine = (target['elf_machine'], target['pe_machine'])
    data = Path(kernel).read_bytes()
    if data[:6] != b'\x7fELF\x02\x01' or struct.unpack_from('<H',data,18)[0] != machine[0]:
        raise ValueError('wrong kernel architecture')
    undefined = subprocess.check_output([arch+'-linux-gnu-nm','-u',str(kernel)],text=True)
    if undefined.strip():
        raise ValueError('unresolved kernel symbols: '+undefined)
    data = Path(efi).read_bytes()
    if data[:2] != b'MZ':
        raise ValueError('no DOS signature')
    pe = struct.unpack_from('<I',data,0x3c)[0]
    if data[pe:pe+4] != b'PE\0\0' or struct.unpack_from('<H',data,pe+4)[0] != machine[1]:
        raise ValueError('wrong PE architecture')
    opt=pe+24
    if struct.unpack_from('<H',data,opt)[0] != 0x20b or struct.unpack_from('<H',data,opt+68)[0] != 10:
        raise ValueError('not a PE32+ EFI application')
    if struct.unpack_from('<Q',data,opt+112+8)[0]:
        raise ValueError('EFI imports hosted DLLs')
    if not struct.unpack_from('<I',data,opt+112+5*8+4)[0]:
        raise ValueError('EFI has no relocations')
    entry = struct.unpack_from('<I', data, opt+16)[0]
    section_count = struct.unpack_from('<H', data, pe+6)[0]
    optional_size = struct.unpack_from('<H', data, pe+20)[0]
    section_table = opt + optional_size
    executable_entry = False
    for index in range(section_count):
        section = section_table + index*40
        virtual_size, virtual_address, raw_size, raw_offset = struct.unpack_from('<IIII', data, section+8)
        flags = struct.unpack_from('<I', data, section+36)[0]
        if raw_offset + raw_size > len(data):
            raise ValueError('truncated PE section')
        if (flags & 0x20000000 and virtual_address <= entry
                and entry - virtual_address < min(virtual_size, raw_size)):
            executable_entry = True
    if not executable_entry:
        raise ValueError('EFI entry is outside executable file-backed sections')
    print('IMAGE CHECK PASS '+arch)

if __name__ == '__main__':
    check(*sys.argv[1:])
