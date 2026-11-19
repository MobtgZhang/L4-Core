#!/usr/bin/env python3
"""Translate our PIE ELF into relocatable UEFI PE32+ (no external Python packages)."""
import struct
from pathlib import Path
from targets import TARGETS

def align(n, a):
    return (n+a-1) & -a

def convert(source, output):
    data = Path(source).read_bytes()
    if data[:6] != b'\x7fELF\x02\x01':
        raise ValueError('expected ELF64 little endian')
    h = struct.unpack_from('<16sHHIQQQIHHHHHH', data)
    _, kind, machine, _, entry, phoff, shoff, _, _, phsize, phnum, shsize, shnum, _ = h
    if kind != 3:
        raise ValueError('EFI intermediate must be PIE')
    target = next(t for t in TARGETS.values() if t['elf_machine'] == machine)
    pe_machine = target['pe_machine']
    loads = []
    for i in range(phnum):
        typ, flags, off, va, pa, filesz, memsz, alignment = struct.unpack_from('<IIQQQQQQ', data, phoff+i*phsize)
        if typ == 1 and memsz:
            if va < 0x1000 or filesz > memsz:
                raise ValueError('invalid EFI segment')
            loads.append((flags, off, va, filesz, memsz))
    end = max(va+memsz for _, _, va, _, memsz in loads)
    memory = bytearray(align(end, 4096))
    for _, off, va, filesz, _ in loads:
        memory[va:va+filesz] = data[off:off+filesz]
    relocations = []
    relative = target['relative_relocation']
    for i in range(shnum):
        s = struct.unpack_from('<IIQQQQIIQQ', data, shoff+i*shsize)
        if s[1] != 4 or not s[2] & 2:  # Only allocated RELA sections.
            continue
        for off in range(s[4], s[4]+s[5], s[9]):
            address, info, addend = struct.unpack_from('<QQq', data, off)
            if info == 0:
                continue
            if info != relative:
                raise ValueError(f'unsupported dynamic relocation {info:#x} at {address:#x}')
            if address+8 > len(memory) or addend < 0:
                raise ValueError('invalid relative relocation')
            struct.pack_into('<Q', memory, address, addend)
            relocations.append(address)
    blocks = bytearray()
    for page in sorted({a & ~4095 for a in relocations}):
        words = [(10 << 12) | (a & 4095) for a in sorted(set(relocations)) if a & ~4095 == page]
        if len(words) & 1:
            words.append(0)
        blocks += struct.pack('<II', page, 8+2*len(words)) + struct.pack('<'+'H'*len(words), *words)
    if not blocks:  # Valid empty relocation block permits firmware placement.
        blocks = bytearray(struct.pack('<II', 0x1000, 8))
    reloc_va = len(memory)
    sections = []
    for index, (flags, off, va, filesz, memsz) in enumerate(loads):
        if va % 4096:
            raise ValueError('load sections must be page aligned')
        characteristics = 0x40000040 | (0x80000000 if flags & 2 else 0) | (0x20000020 if flags & 1 else 0)
        sections.append((f'.load{index}'.encode(), va, memsz, bytes(memory[va:va+memsz]), characteristics))
    sections.append((b'.reloc', reloc_va, len(blocks), bytes(blocks), 0x42000040))
    headers_size = align(0x80+4+20+240+40*len(sections), 512)
    result = bytearray(headers_size)
    result[:2] = b'MZ'
    struct.pack_into('<I', result, 0x3c, 0x80)
    result[0x80:0x84] = b'PE\0\0'
    struct.pack_into('<HHIIIHH', result, 0x84, pe_machine, len(sections), 0, 0, 0, 240, 0x2022)
    o = 0x98
    struct.pack_into('<HBBIIIII', result, o, 0x20b, 0, 0, sum(align(len(s[3]),512) for s in sections if s[4] & 0x20000000), 0, 0, entry, min(s[1] for s in sections))
    struct.pack_into('<QII', result, o+24, 0, 4096, 512)
    struct.pack_into('<HHHHHH', result, o+40, 0, 0, 0, 0, 0, 0)
    struct.pack_into('<III', result, o+52, 0, align(reloc_va+len(blocks),4096), headers_size)
    struct.pack_into('<HH', result, o+68, 10, 0)  # EFI application
    struct.pack_into('<QQQQII', result, o+72, 0x100000, 0x10000, 0x100000, 0x10000, 0, 16)
    struct.pack_into('<II', result, o+112+5*8, reloc_va, len(blocks))
    for i, (name, va, memsz, content, flags) in enumerate(sections):
        fileoff = len(result)
        raw = align(len(content),512)
        struct.pack_into('<8sIIIIIIHHI', result, o+240+i*40, name, memsz, va, raw, fileoff, 0,0,0,0,flags)
        result.extend(content)
        result.extend(bytes(raw-len(content)))
    Path(output).write_bytes(result)

if __name__ == '__main__':
    import sys
    convert(*sys.argv[1:])
