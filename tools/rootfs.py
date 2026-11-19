#!/usr/bin/env python3
"""Build the default EXT4 root without root privileges or a loop mount."""
import shutil
import subprocess

from fonts import install


def build_rootfs(output):
    tree = output/'root'
    if tree.exists():
        shutil.rmtree(tree)
    (tree/'etc').mkdir(parents=True)
    (tree/'etc'/'motd').write_text('D-L4 persistent EXT4 root filesystem\n')
    (tree/'etc'/'fstab').write_text('# Reference platform: second VirtIO disk\n'
                                  '/dev/vdb / ext4 ro 0 1\n')
    (tree/'etc'/'console.conf').write_text('font=Sarasa Mono SC\ncase=preserve\n')
    fonts = install(tree)
    image = output/'rootfs.ext4'
    with image.open('wb') as stream:
        stream.truncate(128 * 1024 * 1024)
    # Keep normal ext4 features, including extent trees, 64-bit group descriptors
    # and metadata checksums. This is a standard filesystem, not a private format.
    subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', '-L', 'L4-ROOT',
                    '-d', str(tree), str(image)], check=True)
    subprocess.run(['e2fsck', '-f', '-n', str(image)], check=True,
                   stdout=subprocess.DEVNULL)
    return fonts
