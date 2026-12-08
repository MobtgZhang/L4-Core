#!/usr/bin/env python3
"""Freestanding compilation; subprocess argument lists, no shell."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
from elf_to_pe import convert

from targets import ROOT, TARGETS
from rootfs import build_rootfs
from font_bitmap import FONT_MODULE, GENERATED, prepare as prepare_font

COMMON = [str(p.relative_to(ROOT)) for folder in ('abi', 'kernel', 'servers', 'drivers') for p in sorted((ROOT/folder).rglob('*.d')) if p.name != 'main.d' and p != ROOT/'drivers/video/font.d' and p.parent != ROOT/'servers/userspace']
COMMON += [str(FONT_MODULE.relative_to(ROOT)), 'runtime/memory.d']

def run(args):
    subprocess.run([str(a) for a in args], cwd=ROOT, check=True)

def compile_d(arch, sources, output, pic=False):
    args = [os.environ.get('LDC', 'ldc2'), '-betterC', '-O2', '-release', '-boundscheck=off', '-checkaction=halt', '-disable-red-zone', '-enable-inlining', '-disable-loop-vectorization', '-disable-slp-vectorization', '-I.', '-c', '-mtriple='+arch+'-unknown-linux-gnu', '-relocation-model='+('pic' if pic else 'static'), '-of='+str(output)]
    args += TARGETS[arch]['compiler_flags']
    args += ['-I' + str(GENERATED)]
    run(args+sources)

def build(arch):
    prepare_font()
    target = TARGETS[arch]
    prefix = arch
    bootname = target['efi_name']
    base = int(target['kernel_base'], 0)
    out = ROOT/'build'/arch
    esp = out/'esp'
    (esp/'EFI'/'BOOT').mkdir(parents=True, exist_ok=True)
    boot_sources = ['runtime/memory.d', 'abi/bootinfo.d','abi/native.d','kernel/support.d','boot/common/elf.d','boot/uefi/protocol.d','boot/uefi/main.d','boot/uefi/graphics.d','drivers/video/framebuffer.d',str(FONT_MODULE.relative_to(ROOT)),'arch/efi.d', 'arch/uefi_video.d', 'arch/uefi_input.d']
    boot_sources += target.get('loader_sources', [])
    compile_d(arch, boot_sources, out/'loader.o', True)
    assembler = prefix+'-linux-gnu-as'
    linker = prefix+'-linux-gnu-ld'
    asflags = target['assembler_flags']
    user_base = int(target['user_base'], 0)
    run([assembler, *asflags, ROOT/'arch'/arch/'user.S', '-o', out/'user-entry.o'])
    user_cc = prefix+'-linux-gnu-gcc'
    run([user_cc, *target['user_c_flags'], '-pipe', '-std=c11', '-Os', '-ffreestanding', '-fno-pie',
         '-fno-stack-protector', '-Wall', '-Wextra', '-Werror', '-Iruntime/l4sys/include',
         '-c', 'tests/userspace/l4sys.c', '-o', out/'l4sys-probe.o'])
    for name, source, image_base in (('user', 'main', user_base),
                                     ('child', 'child', user_base + 0x2000),
                                     ('pager', 'pager', user_base + 0x2000),
                                     ('protection', 'protection', user_base + 0x2000),
                                     ('spinner', 'spinner', user_base + 0x2000),
                                     ('shared-frame', 'shared_frame', user_base + 0x2000),
                                     ('root-reader', None, user_base + 0x2000)):
        user_sources = ['abi/native.d', 'runtime/memory.d', 'runtime/native/syscall.d']
        if source is None:
            user_sources += ['abi/root_reader.d', 'drivers/block/device.d', 'servers/vfs/ext.d',
                             'servers/vfs/volume.d', 'servers/userspace/root_reader.d']
        else:
            user_sources.append(f'tests/userspace/{source}.d')
        user_objects = [out/'user-entry.o', out/f'{name}.o']
        if name == 'user':
            user_sources.append('runtime/l4sys/ipc.d')
            user_objects.append(out/'l4sys-probe.o')
        compile_d(arch, user_sources, out/f'{name}.o')
        user_script = out/f'{name}.ld'
        user_script.write_text(f'''ENTRY(_user_start)
PHDRS {{ text PT_LOAD FLAGS(5); rodata PT_LOAD FLAGS(4); data PT_LOAD FLAGS(6); }}
SECTIONS {{
 . = {image_base:#x};
 .text : {{ *(.text*) }} :text
 . = ALIGN(4096);
 .rodata : {{ *(.rodata*) *(.srodata*) }} :rodata
 . = ALIGN(4096);
 .data : {{ *(.data*) *(.sdata*) *(.got*) }} :data
 .bss : {{ *(.bss*) *(.sbss*) *(COMMON) }} :data
 /DISCARD/ : {{ *(.eh_frame*) *(.comment*) *(.note*) }}
 ASSERT(. <= {user_base + 0xa000:#x}, "Initial user image overlaps stack guard page")
}}
''')
        run([linker, '--no-relax', '-z', 'max-page-size=4096', '-T', user_script,
             *user_objects, '-o', out/f'{name}.elf'])
    run([assembler, *asflags, ROOT/'arch'/arch/'boot.S', '-o',out/'boot.o'])
    loader_script = out/'loader.ld'
    loader_script.write_text('''ENTRY(_efi_entry)
PHDRS { text PT_LOAD FLAGS(5); data PT_LOAD FLAGS(6); dynamic PT_DYNAMIC FLAGS(6); }
SECTIONS {
 . = 0x1000;
 .text : { *(.text*) } :text
 .rodata : { *(.rodata*) *(.srodata*) } :text
 .dynsym : { *(.dynsym) } :text
 .dynstr : { *(.dynstr) } :text
 .hash : { *(.hash) *(.gnu.hash) } :text
 .rela.dyn : { *(.rela*) } :text
 . = ALIGN(4096);
 .data : { *(.data*) *(.sdata*) *(.got*) } :data
 .dynamic : { *(.dynamic) } :data :dynamic
 .bss : { *(.bss*) *(.sbss*) *(COMMON) } :data
 /DISCARD/ : { *(.eh_frame*) *(.comment*) *(.note*) }
}
''')
    run([linker,'-shared','--no-dynamic-linker','-Bsymbolic','--no-relax','-z','max-page-size=4096','-T',loader_script,out/'boot.o',out/'loader.o','-o',out/'loader.elf'])
    convert(out/'loader.elf',esp/'EFI'/'BOOT'/bootname)
    kernel_sources = COMMON + ['boot/common/elf.d', 'tests/contracts.d', 'tests/management.d','tests/runtime.d','tests/ipc.d','tests/fat16.d', 'tests/video.d', 'tests/storage.d', 'tests/smp.d', 'arch/cpu.d', 'kernel/main.d', 'arch/platform.d', 'arch/io.d', 'arch/clock.d', 'arch/firmware/topology.d']
    kernel_sources += ['arch/'+arch+'/machine.d', 'arch/'+arch+'/memory.d', 'arch/'+arch+'/smp.d']
    compile_d(arch, kernel_sources, out/'kernel.o')
    objects = [out/'kernel.o']
    for name in target['kernel_assembly']:
        output = out/(Path(name).stem+'.o')
        run([assembler, *asflags, ROOT/'arch'/arch/name, '-o', output])
        objects.append(output)
    script = out/'kernel.ld'
    script.write_text(f'''ENTRY(_start)
PHDRS {{ text PT_LOAD FLAGS(5); rodata PT_LOAD FLAGS(4); data PT_LOAD FLAGS(6); }}
SECTIONS {{
 . = {base:#x};
 .text : {{ *(.text*) }} :text
 . = ALIGN(4096);
 .rodata : {{ *(.rodata*) *(.srodata*) }} :rodata
 . = ALIGN(4096);
 .data : {{ *(.data*) *(.sdata*) *(.got*) }} :data
 .bss : {{ *(.bss*) *(.sbss*) *(COMMON) }} :data
 . = ALIGN(4096); kernel_end = .;
 /DISCARD/ : {{ *(.eh_frame*) *(.comment*) *(.note*) }}
}}
''')
    run([linker,'--no-relax','-z','max-page-size=4096','-T',script,*objects,'-o',out/'kernel.elf'])
    run(['python3', ROOT/'tools'/'check_image.py', out/'kernel.elf', esp/'EFI'/'BOOT'/bootname, arch])
    shutil.copyfile(out/'kernel.elf',esp/'kernel.elf')
    with tarfile.open(esp/'initrd.tar','w',format=tarfile.USTAR_FORMAT) as archive:
        for name, content in [('etc/',None),('etc/motd',b'D-L4 root service: initrd mounted\n')]:
            info = tarfile.TarInfo(name)
            info.mtime=0; info.uid=info.gid=0
            if content is None:
                info.type=tarfile.DIRTYPE; info.mode=0o755; archive.addfile(info)
            else:
                info.size=len(content); info.mode=0o444; archive.addfile(info,io.BytesIO(content))
    fonts = build_rootfs(out, arch)
    manifest = {
        'architecture': arch,
        'root_filesystem': 'ext4',
        'root_image_sha256': hashlib.sha256((out/'rootfs.ext4').read_bytes()).hexdigest(),
        'fonts': fonts,
        'ldc': subprocess.check_output([os.environ.get('LDC', 'ldc2'), '--version'], text=True).splitlines()[0],
        'user_cc': subprocess.check_output([user_cc, '--version'], text=True).splitlines()[0],
        'linker': subprocess.check_output([linker, '--version'], text=True).splitlines()[0],
        'files': {str(path.relative_to(esp)): hashlib.sha256(path.read_bytes()).hexdigest()
                  for path in sorted(esp.rglob('*')) if path.is_file()},
    }
    (out/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print(f'BUILD PASS {arch}: {esp}')

if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('arch',choices=[*TARGETS,'all'],default='all',nargs='?')
    args=parser.parse_args()
    for arch in TARGETS if args.arch == 'all' else [args.arch]:
        build(arch)
