#!/usr/bin/env python3
"""Boot real firmware + FAT ESP; success requires serial assertions, never a timeout."""
import argparse
import json
import os
from pathlib import Path
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
from build import ROOT, TARGETS
from qmp import DisplayProbe

def image(arch):
    out=ROOT/'build'/arch
    disk=out/'esp.img'
    with disk.open('wb') as f:
        f.truncate(64*1024*1024)
    subprocess.run(['mkfs.vfat','-F','32',str(disk)],check=True,stdout=subprocess.DEVNULL)
    subprocess.run(['mcopy','-s','-i',str(disk),str(out/'esp'/'EFI'),'::/'],check=True)
    for name in ('kernel.elf','initrd.tar'):
        subprocess.run(['mcopy','-i',str(disk),str(out/'esp'/name),'::/'],check=True)
    return disk

def data_image(arch):
    """A disposable copy of the built EXT4 root with separate scratch sectors."""
    out = ROOT/'build'/arch
    disk = out/'data.img'
    shutil.copyfile(out/'rootfs.ext4', disk)
    filesystem_bytes = disk.stat().st_size
    with disk.open('ab') as stream:
        stream.truncate(filesystem_bytes + 1024*1024)
    return disk


def boot(arch, timeout=75, cpus=2, interactive=False, screenshots=False, display='none',
         exercise_menu=False):
    out=ROOT/'build'/arch
    disk=image(arch)
    data=data_image(arch)
    target = TARGETS[arch]
    code = target['firmware_code']
    variables = target['firmware_variables']
    code=os.environ.get('UEFI_CODE_'+arch.upper(),code)
    variables=os.environ.get('UEFI_VARS_'+arch.upper(),variables)
    if not Path(code).is_file() or not Path(variables).is_file():
        raise FileNotFoundError('set UEFI_CODE_'+arch.upper()+' and UEFI_VARS_'+arch.upper())
    varcopy=out/'uefi-vars.fd'
    shutil.copyfile(variables,varcopy)
    args=['qemu-system-'+arch,'-machine',target['qemu_machine'],'-m','512M','-smp',str(cpus),'-display',display,'-serial','stdio','-monitor','none','-no-reboot',
        '-drive',f'if=pflash,format=raw,unit=0,readonly=on,file={code}',
        '-drive',f'if=pflash,format=raw,unit=1,file={varcopy}',
        '-drive',f'if=none,format=raw,id=esp,file={disk}', '-device','virtio-blk-pci,drive=esp',
        '-drive',f'if=none,format=raw,id=data,file={data}',
        '-device','virtio-blk-pci,disable-legacy=on,drive=data']
    # Keep the completed x86 guest alive for screenshots and interactive viewing.
    # Without the debug-exit device, arch_test_exit falls through to arch_halt.
    extra = target['qemu_extra'].copy()
    if screenshots or interactive:
        for position in range(len(extra) - 1):
            if extra[position] == '-device' and extra[position + 1].startswith('isa-debug-exit,'):
                del extra[position:position + 2]
                break
    args += extra
    if screenshots:
        qmp_directory = tempfile.TemporaryDirectory(prefix='dl4-qmp-')
        qmp_socket = Path(qmp_directory.name)/'control.sock'
        args += ['-no-shutdown', '-qmp', f'unix:{qmp_socket},server=on,wait=off']

    if interactive:
        # Preserve the final display even when a guest requests poweroff.
        args += ['-no-shutdown']
        return subprocess.call(args)
    process = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               stdin=subprocess.PIPE if exercise_menu else subprocess.DEVNULL)
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    capture = bytearray()
    deadline = time.monotonic() + timeout
    passed = False
    probe = None
    menu_captured = False
    memory_map_captured = False
    display_error = None

    def send_menu_key(character, code):
        if target.get('menu_input', 'serial') == 'keyboard':
            probe.send_key(code)
        else:
            process.stdin.write(character)
            process.stdin.flush()

    try:
        if screenshots:
            probe = DisplayProbe(qmp_socket, process)
        while time.monotonic()<deadline:
            for key, _ in selector.select(0.2):
                chunk = os.read(key.fileobj.fileno(), 65536)
                if chunk:
                    capture.extend(chunk)
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
            if b'PANIC:' in capture or b'BOOT ERROR:' in capture or b'FAIL ' in capture:
                deadline = min(deadline,time.monotonic()+1)
            if (probe is not None and not menu_captured
                    and b'PASS UEFI GOP graphics menu initialized' in capture):
                probe.capture(out/'gop-menu.png', 'menu')
                menu_captured = True
                if exercise_menu:
                    send_menu_key(b'3', '3')
            if (exercise_menu and not memory_map_captured
                    and b'PASS UEFI GOP memory map initialized' in capture):
                probe.capture(out/'firmware-memory-map.png', 'memory-map')
                memory_map_captured = True
                # First key leaves the map view; the second selects diagnostics.
                send_menu_key(b'\r', 'ret')
                send_menu_key(b'2', '2')
            if b'BOOT TEST PASS' in capture:
                if probe is not None:
                    probe.capture(out/'kernel-vga.png', 'kernel', uname_machine=arch)
                passed = True
                break
            if process.poll() is not None:
                break
    except (OSError, RuntimeError, ValueError) as error:
        display_error = str(error)
    finally:
        if probe is not None:
            probe.close()
        if process.poll() is None:
            process.terminate()
        try:
            remainder = process.communicate(timeout=5)[0]
        except subprocess.TimeoutExpired:
            process.kill()
            remainder = process.communicate()[0]
        capture.extend(remainder)
        selector.close()
        if screenshots:
            qmp_directory.cleanup()
    log = out/'qemu.log'
    log.write_bytes(capture)
    text = capture.decode(errors='replace')
    required = ['D-L4 Native Microkernel -- UEFI', 'D-L4 KERNEL ENTER',
                'CONTRACT TESTS PASS', 'PASS initrd filesystem mounted',
                'PASS managed console IO', 'BOOT TEST PASS']
    required += ['PASS UEFI GOP graphics menu initialized',
                 'PASS native VGA mode programmed after ExitBootServices',
                 'PASS native VGA framebuffer readback',
                 'PASS framebuffer encoding clipping stride and glyph contracts',
                 'PASS user write to supervisor page rejected by hardware',
                 'PASS timer preemption',
                 'PASS userspace demand paging files and managed IO',
                 'PASS user anonymous memory and file handles reclaimed on exit',
                 'PASS userspace IPC timeout with no runnable peer',
                 '$ uname -a',
                 'L4-Core l4-core 0.1.0-dev SMP BetterC ' + arch,
                 'PASS user CPU exception contained to its task',
                 'PASS capability-checked cross-address-space IPC call/reply and timeout',
                 'PASS VirtIO PCI block device initialized',
                 'PASS managed block driver resource ownership',
                 'PASS default EXT4 root mounted from hardware block device',
                 'PASS four system font families streamed from EXT4 root',
                 'PASS hardware block write read and restore',
                 f'SMP discovered CPUs=0x{cpus:016x}']
    if cpus > 1:
        required += ['PASS hardware SMP startup and shared lock stress',
                     'PASS SMP concurrent work dispatch and completion']
    if exercise_menu:
        required += ['PASS UEFI GOP memory map initialized', 'DIAGNOSTICS kernel entry=']
        if not memory_map_captured:
            display_error = display_error or 'firmware memory map was not captured'
    missing = [marker for marker in required if marker not in text]
    failed = any(marker in text for marker in ['PANIC:', 'BOOT ERROR:', 'FAIL '])
    passed = passed and not missing and display_error is None and not failed
    result = {'architecture': arch, 'cpus': cpus, 'passed': passed,
              'missing': missing, 'exit_code': process.returncode,
              'command': args, 'log': str(log)}
    if screenshots:
        result['display'] = {'menu_captured': menu_captured,
                             'error': display_error,
                             'menu': str(out/'gop-menu.png'),
                             'kernel': str(out/'kernel-vga.png')}
        if exercise_menu:
            result['display']['memory_map'] = str(out/'firmware-memory-map.png')
    if display_error:
        print('DISPLAY FAIL: ' + display_error)
    (out/'qemu-result.json').write_text(json.dumps(result,indent=2)+'\n')
    print(f'\nQEMU {"PASS" if passed else "FAIL"} {arch}: {log}')
    return 0 if passed else 1

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('arch', choices=[*TARGETS, 'all'])
    parser.add_argument('--timeout', type=int, default=75)
    parser.add_argument('--cpus', type=int, default=2)
    parser.add_argument('--interactive', action='store_true')
    parser.add_argument('--screenshots', action='store_true',
                        help='verify and save GOP-menu and native-VGA screenshots')
    parser.add_argument('--exercise-menu', action='store_true',
                        help='test memory-map view, return, and diagnostics boot using firmware input')
    parser.add_argument('--display', default='none',
                        help='QEMU display backend; use gtk for an interactive window')
    options = parser.parse_args()
    if options.interactive and options.screenshots:
        parser.error('--interactive and --screenshots cannot be combined')
    if options.exercise_menu and not options.screenshots:
        parser.error('--exercise-menu requires --screenshots')
    if options.cpus < 1 or options.timeout < 1:
        parser.error('--cpus and --timeout must be positive')
    targets = TARGETS if options.arch == 'all' else [options.arch]
    results = [boot(target, timeout=options.timeout, cpus=options.cpus,
                    interactive=options.interactive, screenshots=options.screenshots,
                    display=options.display, exercise_menu=options.exercise_menu)
               for target in targets]
    return int(any(results))


if __name__ == '__main__':
    sys.exit(main())
