# L4-Core

A multi-architecture microkernel development project written in D with LDC
BetterC, targeting **x86-64, AArch64, RISC-V64, and LoongArch64**. The native
kernel ABI is independent of [L4Re](https://github.com/l4re/l4re-core).
This is a working development prototype, not a complete L4Re port.

## Four-architecture uname results

These are unedited captures of QEMU's native VGA display after UEFI Boot Services
have exited. The bootstrap user program calls the native `uname` syscall and
prints `uname -a` through the managed console. This diagnostic runs automatically;
the `$` prompt labels the command and does not imply an interactive shell.

<table>
  <tr>
    <td align="center" width="50%"><strong>x86-64</strong><br><img src="assets/uname-x86_64.png" alt="x86-64 native VGA console showing uname -a" width="512"></td>
    <td align="center" width="50%"><strong>AArch64</strong><br><img src="assets/uname-aarch64.png" alt="AArch64 native VGA console showing uname -a" width="512"></td>
  </tr>
  <tr>
    <td align="center" width="50%"><strong>RISC-V64</strong><br><img src="assets/uname-riscv64.png" alt="RISC-V64 native VGA console showing uname -a" width="512"></td>
    <td align="center" width="50%"><strong>LoongArch64</strong><br><img src="assets/uname-loongarch64.png" alt="LoongArch64 native VGA console showing uname -a" width="512"></td>
  </tr>
</table>

The reported identity is `L4-Core l4-core 0.1.0-dev SMP BetterC <machine>`.
The four PNGs are intentional documentation assets. Build images, font binaries,
logs, temporary scripts, and design reports are excluded from publication.

## Implemented features

- UEFI PE/COFF loader, GOP graphical boot menu, ELF validation, and BootInfo handoff.
- Native QEMU Standard VGA programming after `ExitBootServices()`, with a
  case-preserving Sarasa Mono SC console and mirrored user output.
- Physical page allocation, architecture page tables, demand paging, checked
  cross-page copies, anonymous memory protection, and exit reclamation.
- Two isolated D user tasks, native syscalls, timer preemption, user exception
  containment, and IPC deadlines that progress while all tasks are blocked.
- Capability rights, synchronous IPC call/reply, cancellation, and revocation.
- Firmware CPU topology discovery, auxiliary CPU startup, shared locks, and
  persistent AP work queues with generation-tagged completion tickets.
- Bounded process and job lifecycle models, owner-checked mutexes, exit codes,
  and wait/reap bookkeeping. Dynamic process creation is not yet connected.
- Initrd and RAM VFS, component-prefix mount routing, owner-bound file handles,
  exit cleanup, and writable `/tmp` files.
- Managed VirtIO PCI block IO, bounded MBR/GPT partition discovery and explicit
  partition mounts, and read-only FAT16, FAT32, NTFS, EXT2, EXT3, and EXT4 readers.
- Default EXT4 root with Sarasa, Iosevka, IBM Plex, and Recursive fonts installed.
- Native `uname` identity returned through checked user-memory copies.

VFS and device services currently run inside the kernel. User tasks execute on
the boot CPU; auxiliary CPUs execute independent kernel jobs. General dynamic
ELF process creation, cross-core user scheduling, TLB shootdown, a user-space
pager/root server, disk filesystem writes, journal replay, and L4Re compatibility
remain unimplemented. See [runtime management](docs/runtime-management.md) for
resource limits and concurrency rules.

## Build and run

Run this from the repository root to build x86-64 and open its UEFI menu:

```sh
make run
```

The default display backend is GTK. QEMU serial output stays in the terminal,
and the window remains open after the test kernel finishes. Close it to exit.
The first build downloads pinned font releases. Select another architecture,
CPU count, or display backend with:

```sh
make run ARCH=aarch64
make run ARCH=riscv64
make run ARCH=loongarch64
make run CPUS=4 QEMU_DISPLAY=sdl
make help
```

Menu keys: `1` or Enter boots; `2` enables diagnostics and boots; `3` opens the
firmware memory map; `4` or Escape returns to firmware. The default boot timeout
is three seconds. Press any key to leave the memory-map view.

Dependencies:

- LDC and GNU binutils cross tools for all four architectures.
- QEMU with the corresponding system emulators and EDK2 UEFI firmware.
- Python 3, dosfstools, mtools, and e2fsprogs.
- curl, 7z, and Python Pillow/FreeType for pinned fonts and glyph generation.
- ntfs-3g tools (`mkfs.ntfs` and `ntfscp`) for the complete filesystem test suite.

The validation environment uses LDC 1.43.0, GNU binutils 2.46, and QEMU 10.2.1.
Board, toolchain, and firmware settings live in [arch/targets.json](arch/targets.json).
Override firmware paths with `UEFI_CODE_<ARCH>` and `UEFI_VARS_<ARCH>`, using an
uppercase architecture name, such as `UEFI_CODE_AARCH64`.

`QEMU_DISPLAY` is separate from the desktop's `DISPLAY` environment variable.
Temporary QEMU files default to `build/tmp/`; override `QEMU_TMPDIR` when needed.

## Verification

```sh
make test                       # Hosted contracts and concurrent lock stress
make test-fs                    # Real mkfs fixtures and malformed disk metadata
make build-all                  # Build and check all four EFI/kernel images
make check ARCH=all CPUS=4       # UEFI, VGA pixels, user tasks, IO, and AP work
make check ARCH=all CPUS=1       # Single-CPU path
```

QEMU checks require `BOOT TEST PASS`, architecture-specific `uname` output,
actual user demand faults, memory ownership and reclamation, file/device IO,
IPC timeouts, and exception containment. Multi-CPU runs also require concurrent
AP job completion. Screenshot checks validate the GOP menu, native VGA colors,
and Sarasa glyph pixels, including the `uname` result. Timeouts fail the test.

Results are written to `build/<arch>/qemu-result.json` and `qemu.log`; screenshots
are `gop-menu.png`, `firmware-memory-map.png`, and `kernel-vga.png`. To refresh
the four documentation screenshots after a successful run:

```sh
make check ARCH=all CPUS=4
for arch in x86_64 aarch64 riscv64 loongarch64; do
    cp "build/$arch/kernel-vga.png" "assets/uname-$arch.png"
done
```

The FAT32 ESP contains the EFI loader, kernel, and initrd. After leaving firmware,
the kernel mounts the separate EXT4 root through VirtIO. EXT4 is the default
system root filesystem; UEFI still reads the FAT ESP. Tests use a disposable
copy of the root disk and restore scratch sectors after block-write checks.
Build manifests record compiler versions and SHA-256 hashes under `build/`.

## Source layout

CPU instructions, privilege levels, page tables, interrupts, SMP startup,
platform addresses, and firmware differences belong in `arch/`. Architecture
selection interfaces also live there. Shared allocation, scheduling, capability,
IPC, and ownership policy belongs in `kernel/`; device protocols in `drivers/`;
service logic in `servers/`; public layouts in `abi/`; loading code in `boot/`.
PCI register layouts are device properties shared by all architectures; CPU PCI
configuration access stays behind `arch/io.d`.

Further documentation:

- [Display ownership and native VGA](docs/boot-display.md)
- [Filesystem formats, partition mounts, and read-only limits](docs/filesystems.md)
- [Native syscall ABI](docs/native-abi.md)
- [Runtime management and current limits](docs/runtime-management.md)
- [Font sources, licenses, and reproducible glyph generation](assets/fonts/README.md)

## Local commit plan

The local, ignored `push.sh` previews multiple English commit messages with an
explicit per-file feature description:

```sh
bash push.sh --preview
```

`bash push.sh --commit` creates local commits using the operator's existing Git
identity. It does not push, override authors, or add co-author trailers. Its
allowlist excludes `reports/`, build outputs, font binaries, unrelated files,
and the helper itself. Upload reviewed commits manually.
