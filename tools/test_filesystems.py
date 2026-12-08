#!/usr/bin/env python3
"""Exercise D readers against real mkfs images, without mounting host devices."""
import os
from pathlib import Path
import shutil
import struct
import subprocess

from targets import ROOT

OUT = ROOT/'build'/'filesystem-tests'


def run(*args, **kwargs):
    return subprocess.run([str(a) for a in args], check=True, **kwargs)


def fixtures():
    source = OUT/'source'
    (source/'etc').mkdir(parents=True, exist_ok=True)
    (source/'README.TXT').write_bytes(b'D-L4 filesystem integration\n')
    (source/'EMPTY').write_bytes(b'')
    (source/'LARGE.BIN').write_bytes(bytes((i * 17 + 3) % 251 + 1 for i in range(400123)))
    (source/'etc/motd').write_bytes(b'Nested EXT directory\n')
    (source/'Case.txt').write_bytes(b'A')
    (source/'case.txt').write_bytes(b'a')
    with (source/'SPARSE').open('wb') as stream:
        stream.seek(32768)
        stream.write(b'S')
        stream.truncate(65536)
    for kind, name in enumerate(('fat16', 'fat32', 'ntfs', 'ext2', 'ext3', 'ext4'), 1):
        image = OUT/(name + '.img')
        with image.open('wb') as stream:
            stream.truncate((64 if name == 'fat32' else 32) * 1024 * 1024)
        if name.startswith('ext'):
            run('mkfs.' + name, '-q', '-F', '-b', '1024', '-d', source, image)
        elif name.startswith('fat'):
            run('mkfs.vfat', '-F', name[3:], image, stdout=subprocess.DEVNULL)
            for file in ('README.TXT', 'EMPTY', 'LARGE.BIN'):
                run('mcopy', '-i', image, source/file, '::/' + file)
            if name == 'fat32':
                run('mcopy', '-s', '-i', image, source/'etc', '::/')
        else:
            run('mkfs.ntfs', '-F', '-Q', image, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for file in ('README.TXT', 'EMPTY', 'LARGE.BIN'):
                run('ntfscp', '-f', image, source/file, '/' + file)
        yield kind, image


def corruption_tests(images):
    """Mutate copies only; each rejection runs the real reader with bounds on."""
    temporary = OUT/'corrupt.img'

    def reject(name, source, patches, kind=0, path=None):
        shutil.copyfile(source, temporary)
        with temporary.open('r+b') as stream:
            for offset, value in patches:
                stream.seek(offset)
                stream.write(value)
        print('Testing malformed ' + name, flush=True)
        args = [OUT/'readers', temporary, kind]
        if path:
            args.append(path)
        run(*args)

    fat = images['fat32']
    with fat.open('rb') as stream:
        boot = stream.read(512)
        reserved = struct.unpack_from('<H', boot, 14)[0]
        fats, cluster_sectors = boot[16], boot[13]
        fat_sectors, root = struct.unpack_from('<I', boot, 36)[0], struct.unpack_from('<I', boot, 44)[0]
        data = reserved + fats * fat_sectors
        stream.seek((data + (root - 2) * cluster_sectors) * 512)
        directory = stream.read(cluster_sectors * 512)
    entry = next(at for at in range(0, len(directory), 32)
                 if directory[at:at + 11] == b'LARGE   BIN')
    cluster = struct.unpack_from('<H', directory, entry + 26)[0]
    cluster |= struct.unpack_from('<H', directory, entry + 20)[0] << 16
    reject('FAT32 active FAT', fat, [(40, b'\x82\x00')])
    reject('FAT32 cluster cycle', fat, [(reserved * 512 + cluster * 4, struct.pack('<I', cluster))],
           2, '/LARGE.BIN')
    reject('FAT32 root outside volume', fat, [(44, b'\xff\xff\xff\x0f')])

    ntfs = images['ntfs']
    with ntfs.open('rb') as stream:
        boot = stream.read(512)
    mft = struct.unpack_from('<Q', boot, 48)[0] * boot[13] * 512
    size_code = struct.unpack_from('b', boot, 64)[0]
    record_bytes = 1 << -size_code if size_code < 0 else size_code * boot[13] * 512
    reject('NTFS oversized FILE record', ntfs, [(64, b'\xe0')])
    reject('NTFS MFT update sequence', ntfs, [(mft + 510, b'\x00\x00')])
    reject('NTFS root update sequence', ntfs, [(mft + 5 * record_bytes + 510, b'\x00\x00')],
           3, '/README.TXT')

    ext2 = images['ext2']
    with ext2.open('rb') as stream:
        stream.seek(1024)
        sb = stream.read(1024)
        block_bytes = 1024 << struct.unpack_from('<I', sb, 24)[0]
        inode_bytes = struct.unpack_from('<H', sb, 88)[0]
        first = struct.unpack_from('<I', sb, 20)[0]
        stream.seek((first + 1) * block_bytes + 8)
        table = struct.unpack('<I', stream.read(4))[0]
        root_inode = table * block_bytes + inode_bytes
        stream.seek(root_inode + 40)
        root_block = struct.unpack('<I', stream.read(4))[0]
    reject('EXT2 zero directory record', ext2, [(root_block * block_bytes + 4, b'\x00\x00')],
           4, '/README.TXT')
    reject('EXT2 out of bounds inode table', ext2,
           [((first + 1) * block_bytes + 8, struct.pack('<I', 0xffffffff))], 4, '/README.TXT')
    ext3 = images['ext3']
    with ext3.open('rb') as stream:
        stream.seek(1024 + 96)
        incompatible = struct.unpack('<I', stream.read(4))[0]
    reject('EXT3 needs journal replay', ext3, [(1024 + 96, struct.pack('<I', incompatible | 4))])
    ext4 = images['ext4']
    reject('EXT4 superblock checksum', ext4, [(1024 + 104, b'\xff' * 16)])
    with ext4.open('rb') as stream:
        stream.seek(1024)
        sb = stream.read(1024)
        block_bytes = 1024 << struct.unpack_from('<I', sb, 24)[0]
        first = struct.unpack_from('<I', sb, 20)[0]
        stream.seek((first + 1) * block_bytes + 8)
        table = struct.unpack('<I', stream.read(4))[0]
        root_inode = table * block_bytes + struct.unpack_from('<H', sb, 88)[0]
    reject('EXT4 inode checksum', ext4, [(root_inode + 4, b'\xff\xff\xff\x7f')],
           6, '/README.TXT')


def overwrite_tests(image, kind):
    with image.open('rb') as stream:
        boot = stream.read(512)
        reserved, = struct.unpack_from('<H', boot, 14)
        copies = boot[16]
        fat_sectors, = struct.unpack_from('<I' if kind == 2 else '<H', boot, 36 if kind == 2 else 22)
        directory = (reserved + copies * fat_sectors) * 512
        if kind == 2:
            root, = struct.unpack_from('<I', boot, 44)
            directory += (root - 2) * boot[13] * 512
        stream.seek(directory)
        entries = stream.read(512)
        readme = entries.index(b'README  TXT')
        large = entries.index(b'LARGE   BIN')
        empty = entries.index(b'EMPTY      ')
        cluster_bytes = 4 if kind == 2 else 2
        number_format = '<I' if kind == 2 else '<H'
        cluster, = struct.unpack_from('<H', entries, large + 26)
        if kind == 2:
            cluster |= struct.unpack_from('<H', entries, large + 20)[0] << 16
        stream.seek(reserved * 512 + cluster * cluster_bytes)
        successor, = struct.unpack(number_format, stream.read(cluster_bytes))
        dirty_mask = 0x08000000 if kind == 2 else 0x8000
        stream.seek(reserved * 512 + cluster_bytes)
        clean_entry, = struct.unpack(number_format, stream.read(cluster_bytes))

    modified = OUT/'overwrite.img'
    malformed = [
        ('dirty', [(reserved * 512 + cluster_bytes, struct.pack(number_format, clean_entry & ~dirty_mask))]),
        ('readonly', [(directory + readme + 11, bytes([entries[readme + 11] | 1]))]),
        ('duplicate', [(directory + empty + 26, struct.pack('<H', cluster & 0xffff))]),
        ('mirror', [((reserved + fat_sectors) * 512 + cluster * cluster_bytes, bytes(cluster_bytes))]),
        ('crosslink', [((reserved + copy * fat_sectors) * 512 + (cluster + 2000) * cluster_bytes,
                        struct.pack(number_format, successor)) for copy in range(copies)]),
    ]
    if kind == 2:
        malformed.append(('active', [(40, b'\x80\x00')]))
    for scenario, patches in malformed:
        print(f'Testing {image.stem} overwrite rejection {scenario}', flush=True)
        shutil.copyfile(image, modified)
        with modified.open('r+b') as stream:
            for offset, value in patches:
                stream.seek(offset)
                stream.write(value)
        run(OUT/'readers', modified, kind, scenario, 0)

    print(f'Testing {image.stem} in-place overwrite and remount', flush=True)
    shutil.copyfile(image, modified)
    run(OUT/'readers', modified, kind, 'overwrite', 0)
    run('fsck.fat', '-n', modified)
    content = run('mtype', '-i', modified, '::/LARGE.BIN', stdout=subprocess.PIPE).stdout
    original = (OUT/'source'/'LARGE.BIN').read_bytes()
    patch = bytes((index * 7 + 11) % 256 for index in range(4096))
    assert content == original[:509] + patch + original[509 + len(patch):]
    if kind == 2:
        content = run('mtype', '-i', modified, '::/ETC/MOTD', stdout=subprocess.PIPE).stdout
        assert content == b'nested EXT directory\n'

    first, last = bytes([0x19]) * 512, bytes([0x92]) * 512
    with modified.open('wb') as stream, image.open('rb') as source:
        stream.write(first)
        shutil.copyfileobj(source, stream)
        stream.write(last)
    run(OUT/'readers', modified, kind, 'partition', 1)
    with modified.open('rb') as stream:
        assert stream.read(512) == first
        stream.seek(-512, os.SEEK_END)
        assert stream.read() == last


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    readers = [ROOT/'abi/native.d', ROOT/'drivers/block/device.d',
               *sorted((ROOT/'servers/vfs').glob('*.d')), ROOT/'tests/filesystems.d']
    run(os.environ.get('LDC', 'ldc2'), '-betterC', '-O2', '-release',
        '-boundscheck=on', '-checkaction=halt', '-I' + str(ROOT),
        '-of=' + str(OUT/'readers'), *readers)
    images = {}
    for kind, image in fixtures():
        print(f'Testing {image.stem}', flush=True)
        run(OUT/'readers', image, kind)
        if kind <= 2:
            overwrite_tests(image, kind)
        images[image.stem] = image
    corruption_tests(images)


if __name__ == '__main__':
    main()
