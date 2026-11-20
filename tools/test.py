#!/usr/bin/env python3
import os
import subprocess
from build import ROOT, COMMON
from font_bitmap import GENERATED, prepare as prepare_font

prepare_font()

out = ROOT/'build'/'host'
out.mkdir(parents=True, exist_ok=True)

# The host C runtime supplies memcpy/memset. Never link hardware accessors
# into the host executable: contract tests operate on local buffers and mocks.
hardware_sources = {
    'kernel/support.d',
    'kernel/task/idle.d',
    'runtime/memory.d',
    'drivers/uart/console.d',
    'kernel/smp/bootstrap.d',
    'drivers/pci/device.d',
    'drivers/virtio/block.d',
    'servers/storage/service.d',
    'drivers/video/vga.d',
}
sources = [source for source in COMMON if source not in hardware_sources]
contracts = [
    'boot/common/elf.d',
    'tests/contracts.d', 'tests/management.d',
    'tests/runtime.d',
    'tests/ipc.d',
    'tests/fat16.d',
    'tests/video.d',
    'tests/host.d',
]
command = [
    os.environ.get('LDC', 'ldc2'),
    '-betterC', '-O2', '-release', '-boundscheck=on', '-checkaction=halt',
    '-I' + str(GENERATED), '-I.', '-L-lpthread', '-of=' + str(out/'tests'),
    *sources, *contracts,
]
subprocess.run(command, cwd=ROOT, check=True)
subprocess.run([str(out/'tests')], cwd=ROOT, check=True)
