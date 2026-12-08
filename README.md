# L4-Core

A multi-architecture microkernel development project written in D with LDC
BetterC, targeting **x86-64, AArch64, RISC-V64, and LoongArch64**. The native
kernel ABI is independent of [L4Re](https://github.com/l4re/l4re-core).
This is a working development prototype, not a complete L4Re port.

## `uname -a` on four architectures

Each screenshot comes from a passing four-vCPU QEMU run and shows the native
VGA console after UEFI Boot Services exit. The bootstrap user program runs the
`uname -a` diagnostic through the Native `uname` syscall and prints it to the
managed console. The `$` prompt is part of the diagnostic output, not an
interactive shell. Select any of the four screenshots to open it at full size.

<table>
  <tr>
    <td align="center" width="50%">
      <strong>x86-64</strong><br>
      <a href="assets/uname-x86_64.png"><img src="assets/uname-x86_64.png" alt="Native uname -a output ending in x86_64" width="512"></a>
    </td>
    <td align="center" width="50%">
      <strong>AArch64</strong><br>
      <a href="assets/uname-aarch64.png"><img src="assets/uname-aarch64.png" alt="Native uname -a output ending in aarch64" width="512"></a>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <strong>RISC-V64</strong><br>
      <a href="assets/uname-riscv64.png"><img src="assets/uname-riscv64.png" alt="Native uname -a output ending in riscv64" width="512"></a>
    </td>
    <td align="center" width="50%">
      <strong>LoongArch64</strong><br>
      <a href="assets/uname-loongarch64.png"><img src="assets/uname-loongarch64.png" alt="Native uname -a output ending in loongarch64" width="512"></a>
    </td>
  </tr>
</table>

The reported identity is `L4-Core l4-core 0.1.0-dev SMP BetterC <machine>`.
These screenshots demonstrate the QEMU boot and userspace paths, not bare-metal
compatibility. Only the four gallery PNGs are kept as documentation captures;
build images, font binaries, logs, temporary scripts and design reports stay local.

## Implemented features

- UEFI PE/COFF loader, GOP graphical boot menu, ELF validation, and BootInfo handoff.
- Native QEMU Standard VGA programming after `ExitBootServices()`, with a
  case-preserving Sarasa Mono SC console and mirrored user output. Other display
  setups can use a validated UEFI framebuffer or the serial console.
- Physical page allocation, architecture page tables, demand paging, checked
  cross-page copies, anonymous memory protection, and exit reclamation of user
  images, stacks, heap frames, page tables, and kernel stacks. The kernel also
  reclaims the initrd backing pages after import.
- Two isolated D tasks loaded from `/boot/init.elf` on the EXT4 root with separate
  executable, read-only, and writable segments. Native syscalls, timer preemption,
  user exception containment, and IPC deadlines.
- Capability rights, attenuated parent-to-child delegation, cross-space revocation,
  and synchronous IPC call/reply with cancellation.
- Firmware CPU topology discovery, auxiliary CPU startup, shared locks, and
  persistent AP work queues with generation-tagged tickets and queued-job cancellation.
  All four architectures run preemptible userspace on auxiliary CPUs and support
  task migration, affinity masks and IPI-acknowledged remote task cancellation.
  x86-64 supports xAPIC and x2APIC.
- Capability-scoped spawning from a static ELF on the disk root, with two child
  slots, parent-controlled cancellation and blocking exit waits. An independent
  userspace pager can supply private anonymous pages from immutable frame capabilities.
  Tasks can also share immutable frames through read-only mappings. Revocation
  quiesces the CPUs using affected address spaces before removing those mappings.
- A supervisor direct map for available RAM, supporting user backing pages beyond
  the bootstrap identity window on the paged ports.
- Private capability-scoped IPC endpoints and a C source adapter for L4Sys
  call, send, wait and implicit reply. Messages carry labels and up to eight
  untyped words. C client and server probes exercise the 64-bit UTCB layout.
- Initrd and RAM VFS, component-prefix mount routing, owner-bound file handles,
  size queries, end-relative seek, exit cleanup, and writable `/tmp` files.
- Managed VirtIO PCI block IO and flush behind configured bridges, verified ELF
  root selection across block devices, and FAT16, FAT32, NTFS, EXT2, EXT3, and
  EXT4 readers. FAT16/32 support opt-in fixed-size in-place overwrites.
- A separate userspace EXT root reader serves bounded reads over a Native IPC
  endpoint. A revocable capability restricts its sector reads to the root partition.
- On x86-64, VirtIO block queue MSI-X notifications reach an authorized user
  task with wait, timeout, rearm and revocation.
- Default EXT4 root with Sarasa, Iosevka, IBM Plex, and Recursive fonts installed.
- Native `uname` identity returned through checked user-memory copies.

The main VFS namespace and device drivers still run inside the kernel. Open
work includes concurrent threads in one address space and their TLB shootdown,
writable dataspaces, FAT allocation and recovery, NTFS/EXT writes, driver
isolation with IOMMUs, IRQ routing on the other targets, and the L4Re Runtime.
The platform matrix covers QEMU q35 and virt machines, with x86-64 KVM
coverage. Four-architecture bare-metal validation is pending. See the
[runtime management guide](docs/runtime-management.md), [L4Sys adapter reference](docs/l4sys.md),
and [Fiasco reference tests](tests/reference/fiasco/README.md).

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

- LDC and GNU binutils cross tools for all four architectures. The IPC regression
  client also uses the corresponding `<arch>-linux-gnu-gcc` C compilers.
- QEMU with the corresponding system emulators and EDK2 UEFI firmware.
- Python 3.11+, dosfstools, mtools with `SOURCE_DATE_EPOCH`, and e2fsprogs with
  libarchive input support for `mkfs.ext4 -d -`.
- curl, 7z, and Python Pillow/FreeType for pinned fonts and glyph generation.
- ntfs-3g tools (`mkfs.ntfs` and `ntfscp`) for the complete filesystem test suite.

The validation environment uses LDC 1.43.0, GNU binutils 2.46, and QEMU 10.2.1.
Board, toolchain, and firmware settings live in [arch/targets.json](arch/targets.json).
Override firmware paths with `UEFI_CODE_<ARCH>` and `UEFI_VARS_<ARCH>`, using an
uppercase architecture name, such as `UEFI_CODE_AARCH64`.

`QEMU_DISPLAY` is separate from the desktop's `DISPLAY` environment variable.
Temporary QEMU files default to `/tmp`. Set `QEMU_TMPDIR` to change the location.

## Verification

```sh
make test                       # Hosted contracts and concurrent lock stress
make test-fs                    # Real mkfs fixtures and malformed disk metadata
make build-all                  # Build and check all four EFI/kernel images
make test-repro ARCH=all        # Compare complete disk hashes from two builds
make check ARCH=all CPUS=4       # UEFI, VGA, task migration, paging, and storage
make check ARCH=all CPUS=1       # Single-CPU path
make test-l4-diff                # Compare existing Fiasco and Native IPC logs
```

QEMU checks require `BOOT TEST PASS`, architecture-specific `uname` output,
actual user demand faults, memory ownership and reclamation, file/device IO,
ELF child creation and paging, L4Sys adapter calls, IPC timeouts, and exception
containment. Multi-CPU runs also require AP job completion, userspace migration,
and hardware write protection after a mapping downgrade. Screenshot checks
validate the GOP menu, native VGA colors, and Sarasa glyph pixels, including the
`uname` result. Timeouts fail the test. See the [Fiasco reference run
instructions](tests/reference/fiasco/README.md) to generate the IPC comparison logs.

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
the kernel selects the Linux filesystem partition on the separate VirtIO GPT disk,
mounts EXT4, and validates the architecture-specific D bootstrap ELF before mapping
its executable pages. The GPT image also includes a marked partition for the
experimental `/data` file store. The store supports up to 16 flat files of 2 KiB
each and uses two checksummed copies per file. Hosted tests cover remount and
fallback after corruption of the latest copy. Recovery after physical power loss
remains unverified. Block-write checks run on a separate scratch
partition and restore the original sector contents.
Build manifests record compiler versions and SHA-256 hashes under `build/`.
The reproducibility check compares the manifest, FAT ESP and GPT data disk
under the installed toolchain. Cross-host toolchain reproducibility is unverified.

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
- [Fiasco and L4Re source analysis and test gates](docs/l4-upstream-analysis.md)
- [Font sources, licenses, and reproducible glyph generation](assets/fonts/README.md)

## Local commit plan

If you have the local `push.sh` helper, preview its six English commit messages
and the per-file change descriptions without staging anything:

```sh
bash push.sh --preview
```

`bash push.sh --commit` requires that nothing is already staged and uses your
existing Git identity. It stages only changed paths explicitly listed in
the plan, including the obsolete idle module's deletion. The gallery images are
already tracked; `reports/`, generated build output, temporary files, and the
helper itself are not staged. The helper never pushes. Review and upload the
local commits manually.
