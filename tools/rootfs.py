#!/usr/bin/env python3
"""Build the default EXT4 root without root privileges or a loop mount."""
import os
import shutil
import subprocess
import tarfile
import tempfile
import uuid

from fonts import install

IMAGE_EPOCH = 946684800


def build_rootfs(output, arch):
    tree = output/'root'
    if tree.exists():
        shutil.rmtree(tree)
    (tree/'etc').mkdir(parents=True)
    (tree/'boot').mkdir()
    shutil.copyfile(output/'user.elf', tree/'boot'/'init.elf')
    shutil.copyfile(output/'child.elf', tree/'boot'/'child.elf')
    shutil.copyfile(output/'pager.elf', tree/'boot'/'pager.elf')
    shutil.copyfile(output/'protection.elf', tree/'boot'/'protection.elf')
    shutil.copyfile(output/'spinner.elf', tree/'boot'/'spinner.elf')
    shutil.copyfile(output/'shared-frame.elf', tree/'boot'/'shared-frame.elf')
    shutil.copyfile(output/'root-reader.elf', tree/'boot'/'root-reader.elf')
    (tree/'etc'/'motd').write_text('D-L4 persistent EXT4 root filesystem\n')
    (tree/'etc'/'fstab').write_text('# Reference platform: second VirtIO disk\n'
                                  '/dev/vdb1 / ext4 ro 0 1\n')
    (tree/'etc'/'console.conf').write_text('font=Sarasa Mono SC\ncase=preserve\n')
    fonts = install(tree)
    image = output/'rootfs.ext4'
    with image.open('wb') as stream:
        stream.truncate(128 * 1024 * 1024)
    volume_id = str(uuid.uuid5(uuid.NAMESPACE_OID, 'l4-core-ext4:' + arch))
    options = f'root_owner=0:0,root_perms=0755,hash_seed={volume_id},lazy_itable_init=0,lazy_journal_init=0'
    env = {**os.environ, 'E2FSPROGS_FAKE_TIME': str(IMAGE_EPOCH), 'TZ': 'UTC'}
    with tempfile.TemporaryFile(dir=output) as payload:
        with tarfile.open(fileobj=payload, mode='w', format=tarfile.USTAR_FORMAT) as archive:
            for path in sorted(tree.rglob('*')):
                entry = archive.gettarinfo(str(path), path.relative_to(tree).as_posix())
                entry.uid = entry.gid = 0
                entry.uname = entry.gname = ''
                entry.mtime = IMAGE_EPOCH
                entry.mode = 0o755 if path.is_dir() or path.parent == tree/'boot' else 0o644
                if path.is_dir():
                    archive.addfile(entry)
                else:
                    with path.open('rb') as content:
                        archive.addfile(entry, content)
        payload.seek(0)
        subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', '-L', 'L4-ROOT', '-U', volume_id,
                        '-E', options, '-d', '-', str(image)], stdin=payload, env=env, check=True)
    subprocess.run(['e2fsck', '-f', '-n', str(image)], check=True,
                   stdout=subprocess.DEVNULL)
    return fonts
