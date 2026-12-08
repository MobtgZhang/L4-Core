#!/usr/bin/env python3
"""Boot real firmware + FAT ESP; success requires serial assertions, never a timeout."""
import argparse
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import uuid
import zlib
from build import ROOT, TARGETS
from qmp import DisplayProbe
from rootfs import IMAGE_EPOCH

FIRMWARE_RETURN = b'Returning to UEFI firmware'
FIRMWARE_RESUMED = (b'BdsDxe: loading ', b'BdsDxe: starting ', b'UEFI Interactive Shell',
                    b'Boot Maintenance Manager')

def image(arch):
    out=ROOT/'build'/arch
    disk=out/'esp.img'
    with disk.open('wb') as f:
        f.truncate(64*1024*1024)
    env = {**os.environ, 'SOURCE_DATE_EPOCH': str(IMAGE_EPOCH), 'TZ': 'UTC'}
    subprocess.run(['mkfs.vfat','--invariant','-F','32',str(disk)],env=env,check=True,stdout=subprocess.DEVNULL)
    subprocess.run(['mcopy','-s','-i',str(disk),str(out/'esp'/'EFI'),'::/'],env=env,check=True)
    for name in ('kernel.elf','initrd.tar'):
        subprocess.run(['mcopy','-i',str(disk),str(out/'esp'/name),'::/'],env=env,check=True)
    return disk

def data_image(arch):
    """Package the EXT4 root, IO scratch space, persistent data and FAT test volume."""
    out = ROOT/'build'/arch
    disk = out/'data.img'
    root = out/'rootfs.ext4'
    sector_size = 512
    root_start = 2048
    root_end = root_start + (root.stat().st_size + sector_size - 1) // sector_size - 1
    scratch_start = (root_end // 2048 + 1) * 2048
    data_start = scratch_start + 2048
    fat_start = data_start + 2048
    fat_sectors = 32768
    last_usable = fat_start + fat_sectors - 1
    backup_entries = last_usable + 1
    backup_header = backup_entries + 32
    disk_guid = uuid.uuid5(uuid.NAMESPACE_OID, 'l4-core-qemu:' + arch)
    entries = bytearray(128 * 128)
    for index, (kind, name, first, last) in enumerate([
        ('0fc63daf-8483-4772-8e79-3d69d8477de4', 'L4-Core root', root_start, root_end),
        ('42a07f48-62de-4cb7-8fd3-4fd2b8cb650d', 'QEMU scratch', scratch_start, data_start - 1),
        ('263f45bc-de07-4337-8510-9e6cb5cbadf3', 'L4-Core data', data_start, fat_start - 1),
        ('83216ea5-dc7b-45ce-b801-60b5b1e2bc68', 'QEMU FAT test', fat_start, last_usable),
    ]):
        struct.pack_into('<16s16sQQQ72s', entries, index * 128, uuid.UUID(kind).bytes_le,
                         uuid.uuid5(disk_guid, name).bytes_le, first, last, 0,
                         name.encode('utf-16le'))

    def header(location, alternate, entries_lba):
        data = bytearray(sector_size)
        struct.pack_into('<8sIIIIQQQQ16sQIII', data, 0, b'EFI PART', 0x10000, 92, 0, 0,
                         location, alternate, 34, last_usable, disk_guid.bytes_le,
                         entries_lba, 128, 128, zlib.crc32(entries))
        struct.pack_into('<I', data, 16, zlib.crc32(data[:92]))
        return data

    mbr = bytearray(sector_size)
    struct.pack_into('<B3sB3sII', mbr, 446, 0, b'\x00\x02\x00', 0xee, b'\xff'*3,
                     1, min(backup_header, 0xffffffff))
    mbr[510:] = b'\x55\xaa'
    with disk.open('wb') as stream, root.open('rb') as source:
        stream.write(mbr)
        stream.write(header(1, backup_header, 2))
        stream.write(entries)
        stream.seek(root_start * sector_size)
        shutil.copyfileobj(source, stream)
        stream.seek(scratch_start * sector_size)
        stream.write(b'L4-CORE QEMU SCRATCH V1')
        stream.seek(data_start * sector_size)
        stream.write(b'L4-CORE DATA V1')
        with tempfile.TemporaryDirectory(dir=out) as directory:
            volume = Path(directory) / 'fat.img'
            fixture = Path(directory) / 'fixture.bin'
            with volume.open('wb') as temporary:
                temporary.truncate(fat_sectors * sector_size)
            fixture.write_bytes(bytes((index * 17 + 0x5a) & 255 for index in range(3072)))
            os.utime(fixture, (IMAGE_EPOCH, IMAGE_EPOCH))
            env = {**os.environ, 'SOURCE_DATE_EPOCH': str(IMAGE_EPOCH), 'TZ': 'UTC'}
            subprocess.run(['mkfs.vfat', '--invariant', '-F', '16', '-s', '2', str(volume)],
                           env=env, check=True, stdout=subprocess.DEVNULL)
            subprocess.run(['mcopy', '-m', '-i', str(volume), str(fixture), '::/FIXTURE.BIN'],
                           env=env, check=True)
            stream.seek(fat_start * sector_size)
            with volume.open('rb') as source:
                shutil.copyfileobj(source, stream)
        stream.seek(backup_entries * sector_size)
        stream.write(entries)
        stream.write(header(backup_header, 1, backup_entries))
    return disk


def boot(arch, timeout=75, cpus=2, interactive=False, screenshots=False, display='none',
         exercise_menu=False, return_to_firmware=False, no_video=False, firmware_framebuffer=False,
         extra_block_device=False, kvm_x2apic=False, memory_mib=512, require_ram_above=0):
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
    args=['qemu-system-'+arch,'-machine',target['qemu_machine'],'-m',f'{memory_mib}M','-smp',str(cpus),'-display',display,'-serial','stdio','-monitor','none','-no-reboot',
        '-drive',f'if=pflash,format=raw,unit=0,readonly=on,file={code}',
        '-drive',f'if=pflash,format=raw,unit=1,file={varcopy}']
    if kvm_x2apic:
        args += ['-accel', 'kvm', '-cpu', 'host,+x2apic,enforce']
    if extra_block_device:
        decoy = out/'blank-block.img'
        with decoy.open('wb') as stream:
            stream.truncate(8 * 1024 * 1024)
        args += ['-drive', f'if=none,format=raw,id=blank,readonly=on,file={decoy}',
                 '-device', 'virtio-blk-pci,disable-legacy=on,drive=blank']
    args += ['-drive',f'if=none,format=raw,id=esp,file={disk}', '-device','virtio-blk-pci,drive=esp',
        '-drive',f'if=none,format=raw,id=data,file={data}',
        '-device','pcie-root-port,id=storage-port,chassis=1',
        '-device','virtio-blk-pci,bus=storage-port,disable-legacy=on,drive=data']
    # Keep the completed x86 guest alive for screenshots and interactive viewing.
    # Without the debug-exit device, arch_test_exit falls through to arch_halt.
    extra = target['qemu_extra'].copy()
    if no_video or firmware_framebuffer:
        for option in (('-vga', 'std'), ('-device', 'VGA')):
            if option[1] in extra:
                start = extra.index(option[1]) - 1
                del extra[start:start + 2]
        extra += ['-vga', 'none']
    if firmware_framebuffer:
        extra += ['-device', 'ramfb']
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
                               stdin=subprocess.PIPE if exercise_menu or return_to_firmware
                               else subprocess.DEVNULL)
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    capture = bytearray()
    deadline = time.monotonic() + timeout
    passed = False
    probe = None
    menu_captured = False
    memory_map_captured = False
    display_error = None
    menu_image = out/('firmware-return-menu.png' if return_to_firmware else 'gop-menu.png')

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
                probe.capture(menu_image, 'menu')
                menu_captured = True
                if exercise_menu:
                    send_menu_key(b'3', '3')
                if return_to_firmware:
                    send_menu_key(b'4', '4')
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
            if return_to_firmware:
                after_return = capture.partition(FIRMWARE_RETURN)[2]
                if any(marker in after_return for marker in FIRMWARE_RESUMED):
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
    profile = ('qemu-x2apic' if kvm_x2apic else 'qemu-firmware-return' if return_to_firmware else
               'qemu-no-video' if no_video else 'qemu-firmware-framebuffer' if firmware_framebuffer else 'qemu')
    if memory_mib != 512:
        profile += f'-{memory_mib}m'
    log = out/(profile + '.log')
    log.write_bytes(capture)
    text = capture.decode(errors='replace')
    required = ['D-L4 Native Microkernel -- UEFI', 'D-L4 KERNEL ENTER',
                'CONTRACT TESTS PASS', 'PASS initrd filesystem mounted',
                'PASS initrd backing reclaimed after VFS import',
                'PASS managed console IO', 'PASS supervisor direct RAM map highest free page=', 'BOOT TEST PASS']
    if kvm_x2apic:
        required += ['PASS x86 local APIC mode x2APIC']
    if arch == 'x86_64':
        required += ['PASS capability-scoped VirtIO MSI-X delivery, timeout, rearm and revoke']
    if no_video:
        required += ['GOP unavailable: using firmware text console', 'Console uses serial only']
    elif firmware_framebuffer:
        required += ['PASS UEFI GOP graphics menu initialized', 'Console uses the UEFI framebuffer handoff']
    else:
        required += ['PASS UEFI GOP graphics menu initialized',
                     'PASS native VGA mode programmed after ExitBootServices',
                     'PASS native VGA framebuffer readback']
    required += ['PASS framebuffer encoding clipping stride and glyph contracts',
                 'PASS user write to supervisor page rejected by hardware',
                 'PASS timer preemption',
                 'PASS userspace demand paging files and managed IO',
                 'PASS userspace file size and end-relative seek',
                 'PASS persistent file update and damaged-bank recovery contracts',
                 'PASS userspace ELF data and zero-filled BSS are isolated',
                 'PASS user anonymous memory and file handles reclaimed on exit',
                 'PASS user image and stack frames reclaimed on exit',
                 'PASS task page tables reclaimed on exit',
                 'PASS capability-scoped process spawn, wait and slot reuse',
                 'PASS parent cancelled a page-faulted child and reaped its exit status',
                 'PASS root task mediated anonymous faults from an independent child ELF',
                 'PASS userspace pager supplied a private page and rejected replay',
                 'PASS userspace pager rejected a fault and retired its reply token',
                 'PASS userspace pager wait timed out and could be retried',
                 'PASS independent userspace pager resolved from an immutable frame capability',
                 'PASS pager binding and client cancellation on pager exit',
                 'PASS private IPC endpoint and read-only shared frame revocation',
                 'PASS userspace EXT4 root reader IPC and partition capability revocation',
                 'PASS attenuated parent-to-child capability delegation and revocation',
                 'PASS userspace IPC timeout with no runnable peer',
                 'PASS L4Sys C one-word call reached a Native IPC server',
                 'PASS L4Sys C send wait reply and relative timeout',
                 'L4-DIFF ipc-multi request=-9:8 reply=19:2 empty=7:-7',
                 'L4-DIFF utcb mr=0:63 br=512:58 tcr=984 user-preserved',
                 'L4-DIFF ipc-send label=90 words=0',
                 '$ uname -a',
                 'L4-Core l4-core 0.1.0-dev SMP BetterC ' + arch,
                 'PASS user CPU exception contained to its task',
                 'PASS capability-checked cross-address-space IPC call/reply and timeout',
                 'PASS VirtIO PCI block device initialized',
                 'PASS managed block driver resource ownership',
                 'PASS default EXT4 root mounted from hardware block device',
                 'PASS EXT4 root selected from validated primary and backup GPT',
                 'PASS bootstrap user ELF validated and loaded from EXT4',
                 'PASS VirtIO root disk discovered behind a PCI bridge',
                 'PASS four system font families streamed from EXT4 root',
                 'PASS hardware block write read and restore',
                 'PASS managed VirtIO block flush',
                 'PASS persistent data file remounted through managed VirtIO',
                 'PASS FAT16 overwrite flushed remounted and restored through managed VirtIO',
                 f'SMP discovered CPUs=0x{cpus:016x}']
    if cpus > 1:
        required += ['PASS hardware SMP startup and shared lock stress',
                     'PASS SMP concurrent work dispatch and completion',
                     'PASS cross-CPU mapping downgrade release and remap',
                     'PASS primed readonly mapping on CPU 0',
                     'PASS primed readonly mapping on CPU 1',
                     'PASS hardware write protection after migration to both CPUs',
                     'PASS remote user CPU quiesced and local translations invalidated',
                     'PASS userspace executed on CPU mask=']
    if extra_block_device:
        required += ['PASS VirtIO root selected after discarding a non-root disk']
    if exercise_menu:
        required += ['PASS UEFI GOP memory map initialized', 'DIAGNOSTICS kernel entry=']
        if not memory_map_captured:
            display_error = display_error or 'firmware memory map was not captured'
    if return_to_firmware:
        required = ['D-L4 Native Microkernel -- UEFI', 'PASS UEFI GOP graphics menu initialized',
                    FIRMWARE_RETURN.decode()]
        if not passed:
            display_error = display_error or 'firmware did not resume boot selection'
        if b'D-L4 KERNEL ENTER' in capture:
            display_error = 'the loader entered the kernel after the firmware return selection'
    missing = [marker for marker in required if marker not in text]
    if cpus > 1 and not return_to_firmware:
        dispatch = re.search(r'PASS userspace executed on CPU mask=0x([0-9a-f]+) migrations=0x([0-9a-f]+)', text)
        if not dispatch or int(dispatch[1], 16).bit_count() < 2 or not int(dispatch[2], 16):
            missing.append('userspace execution on multiple CPUs with a nonzero migration count')
    ram_probe = re.search(r'PASS supervisor direct RAM map highest free page=0x([0-9a-f]+)', text)
    highest_page = int(ram_probe[1], 16) if ram_probe else 0
    if require_ram_above and highest_page < require_ram_above:
        missing.append(f'supervisor RAM access at or above {require_ram_above:#x}')
    failed = any(marker in text for marker in ['PANIC:', 'BOOT ERROR:', 'FAIL '])
    passed = passed and not missing and display_error is None and not failed
    result = {'architecture': arch, 'cpus': cpus, 'memory_mib': memory_mib, 'highest_ram_page': highest_page, 'passed': passed,
              'missing': missing, 'exit_code': process.returncode,
              'command': args, 'log': str(log)}
    if screenshots:
        result['display'] = {'menu_captured': menu_captured,
                             'error': display_error,
                             'menu': str(menu_image)}
        if not return_to_firmware:
            result['display']['kernel'] = str(out/'kernel-vga.png')
        if exercise_menu:
            result['display']['memory_map'] = str(out/'firmware-memory-map.png')
    if display_error:
        print('DISPLAY FAIL: ' + display_error)
    result_name = profile + ('-result.json' if profile == 'qemu' else '.json')
    (out/result_name).write_text(json.dumps(result,indent=2)+'\n')
    print(f'\nQEMU {"PASS" if passed else "FAIL"} {arch}: {log}')
    return 0 if passed else 1

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('arch', choices=[*TARGETS, 'all'])
    parser.add_argument('--timeout', type=int, default=75)
    parser.add_argument('--cpus', type=int, default=2)
    parser.add_argument('--memory-mib', type=int, default=512)
    parser.add_argument('--require-ram-above', type=lambda address: int(address, 0), default=0)
    parser.add_argument('--kvm-x2apic', action='store_true',
                        help='require x86-64 KVM and exercise the x2APIC startup path')
    parser.add_argument('--extra-block-device', action='store_true',
                        help='probe a blank VirtIO disk before selecting the root disk')
    parser.add_argument('--interactive', action='store_true')
    parser.add_argument('--screenshots', action='store_true',
                        help='verify and save GOP-menu and native-VGA screenshots')
    video = parser.add_mutually_exclusive_group()
    video.add_argument('--no-video', action='store_true',
                       help='boot without an emulated display adapter and verify serial fallback')
    video.add_argument('--firmware-framebuffer', action='store_true',
                       help='use ramfb instead of VGA and verify the UEFI framebuffer handoff')
    menu = parser.add_mutually_exclusive_group()
    menu.add_argument('--exercise-menu', action='store_true',
                      help='test memory-map view, return to menu, and diagnostics boot')
    menu.add_argument('--return-to-firmware', action='store_true',
                      help='test selecting Return to firmware without entering the kernel')
    parser.add_argument('--display', default='none',
                        help='QEMU display backend; use gtk for an interactive window')
    options = parser.parse_args()
    if options.interactive and options.screenshots:
        parser.error('--interactive and --screenshots cannot be combined')
    if options.no_video and options.screenshots:
        parser.error('--no-video and --screenshots cannot be combined')
    if (options.exercise_menu or options.return_to_firmware) and not options.screenshots:
        parser.error('menu tests require --screenshots')
    if options.cpus < 1 or options.timeout < 1:
        parser.error('--cpus and --timeout must be positive')
    if options.memory_mib < 1 or options.require_ram_above < 0:
        parser.error('memory size must be positive and the RAM probe address nonnegative')
    if options.require_ram_above and options.return_to_firmware:
        parser.error('--require-ram-above requires a kernel boot')
    if options.kvm_x2apic and (options.arch != 'x86_64' or options.cpus < 2 or options.return_to_firmware):
        parser.error('--kvm-x2apic requires x86_64 with at least two CPUs and a kernel boot')
    targets = TARGETS if options.arch == 'all' else [options.arch]
    results = [boot(target, timeout=options.timeout, cpus=options.cpus,
                    interactive=options.interactive, screenshots=options.screenshots,
                    display=options.display, exercise_menu=options.exercise_menu,
                    return_to_firmware=options.return_to_firmware, no_video=options.no_video,
                    firmware_framebuffer=options.firmware_framebuffer,
                    extra_block_device=options.extra_block_device, kvm_x2apic=options.kvm_x2apic,
                    memory_mib=options.memory_mib, require_ram_above=options.require_ram_above)
               for target in targets]
    return int(any(results))


if __name__ == '__main__':
    sys.exit(main())
