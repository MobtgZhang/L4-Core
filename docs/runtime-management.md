# Native runtime management

The same D/BetterC policies run on x86-64, AArch64, RISC-V64 and LoongArch64.
`arch/<target>/machine.d` owns saved registers, privilege transitions, interrupts
and initial page-table construction. `arch/<target>/memory.d` encodes user leaf
entries. The architecture transition code synchronizes the local TLB.

## Memory and task lifetime

`kernel/memory/physical.d` tracks UEFI conventional RAM and exact allocation
ownership. The loader frees ELF staging pages before leaving firmware. The
kernel checks that the rounded initrd range is loader data and disjoint from
reserved boot ranges. It recovers those pages after the VFS copies the USTAR contents. Other boot
allocations remain reserved. `kernel/memory/space.d` owns each
process's anonymous regions and committed frames. A permitted translation fault
allocates and maps a zeroed frame immediately for an initial task, or suspends a
spawned child while its designated pager handles the fault. Invalid addresses and permission
faults terminate the faulting user task. Anonymous memory cannot be executable.

Each user process maps static ELF segments within seven pages at the bootstrap
address, with a separate RW/NX stack page, guard pages and a bounded anonymous
aperture in the same leaf table. The loader reads a static ELF of at most 64 KiB
from EXT4, checks the target architecture, denies writable-executable segments,
and zeroes BSS. Limits are 16 regions and 64 anonymous pages per process. A
protection change covers a complete region and release takes its exact base.
Unmapping and TLB invalidation precede frame reuse. Exit and fatal user exceptions
release image, user-stack and anonymous frames along with file handles. Page tables
are reclaimed after the last CPU switches away. Exception stacks are per CPU.

Checked IO validates the entire range, resolves lazy pages, and copies through
owned physical mappings. It never dereferences arbitrary user virtual pointers
in supervisor mode. File reads validate destinations before advancing offsets.
The two initial tasks share virtual addresses but have separate physical frames.
Kernel entries and filesystem/driver operations are serialized by the dispatch lock.

`kernel/task/execution.d` provides common scheduling, capability and IPC policy.
The platform timer preempts user execution at 100 Hz. When every user task is
blocked, the boot CPU polls the monotonic clock in `kernel/task/dispatch.d` and
expires IPC, process and pager deadlines. This idle loop runs with interrupts masked.
Interrupt-driven devices will need an interruptible idle context. CPU faults from user execution are
contained to the task; supervisor faults remain fatal diagnostics.

## Page tables

Every port builds four-level address translation. x86-64 and AArch64 use their
native four-level tables (PGD/PUD/PMD/PTE). RISC-V uses Sv48 with PGD/PUD/PMD/PTE,
SATP mode 9 and a user aperture at 4 GiB. LoongArch uses PGD/PUD/PMD/PTE with
shifts 39/30/21/12, `PWCTL0` describing the PTE/PMD/PUD fields and `PWCTL1`
encoded as `39 | 9 << 6`; its refill handler walks `lddir 3`, `lddir 2`,
`lddir 1`, then `ldpte`. Each address space belongs to one user thread. The trap
path switches to the kernel root and invalidates local user translations before
clearing CPU ownership. Mutations and reclamation take place only when that space
is inactive, and the next activation invalidates locally again. Remote cancellation
kicks the execution owner with an APIC, GICv2, SBI or LoongArch IOCSR IPI. The
target publishes its acknowledgement after switching to the kernel root and
invalidating translations, before acquiring the dispatch lock. The sender holds
that lock through the mapping update or task stop, so the target cannot reactivate
the old root. Shared-frame revocation collects the owners of all affected address
spaces, sends kicks and waits for every live root to quiesce before erasing the
mappings. Page-table reuse waits for the former owner to detach its saved
context. Concurrent activation of one address space on multiple CPUs and
shootdown for that case remain open. Supervisor IO windows are installed as
physical mappings so they survive replacement of the firmware page table.
The supervisor direct map covers UEFI conventional RAM and the reclaimed initrd
within the target's physical address aperture. x86-64 and RISC-V64 share the top
half of the kernel page tables across user roots. AArch64 uses `TTBR1_EL1`.
LoongArch64 uses the PLV0 cached direct-mapped window. The paged ports map RAM
with non-executable leaves and use 1 GiB, 2 MiB or 4 KiB entries according to
CPU support and range alignment. The fixed low mappings still serve bootstrap
kernel stacks, task page tables and VirtIO buffers. DMA descriptors keep physical
addresses. At first user trap the kernel verifies the first and last free page
of each extent through the new alias. User image loading, demand allocation and
checked copies then use the direct map. User backing allocation can use frames
above the low bootstrap window.

## Synchronization

`kernel/sync.d` provides the common primitives. `SpinLock` uses a CAS transition
from free to held and release is publish/acquire; `Mutex` additionally records an
owner identity, so an unlock by another task returns `denied`. `kernel/smp/manager.d`
re-exports `SpinLock` for AP coordination, and `kernel/smp/work.d` uses the same
primitives for mailbox publication. The dispatch lock serializes allocator,
scheduler and service state across CPUs.

## SMP

CPU topology, startup mechanisms and spin-loop instructions live in `arch/`.
`kernel/smp/manager.d` tracks discovery/start/acknowledgement. After startup APs
consume `kernel/smp/work.d` mailboxes, rather than parking permanently. The pool
supports at most 64 CPUs, one outstanding job per auxiliary CPU, generation-tagged
tickets, completion results and acknowledged idle-worker shutdown.

The x86-64 bootstrap CPU selects x2APIC when CPUID advertises it and uses the
full APIC ID in the MSR interrupt command. The xAPIC MMIO path remains available.
Run `python3 tools/qemu.py x86_64 --kvm-x2apic --cpus 4` with `/dev/kvm` to
exercise the x2APIC path. The conventional QEMU matrix also tests xAPIC.

Coordinators can submit, cancel and collect work through a per-mailbox lock. Each AP
is its mailbox's sole consumer. Release/acquire operations publish job arguments,
completion values and writes performed by a job. Cancellation succeeds only before
the worker starts the job. The argument must remain valid until cancellation or
collection succeeds. The caller supplies independent work and serializes access
to shared state. APs join the user scheduler after boot work completes. Timer
preemption and blocking kernel entries allow runnable tasks to migrate. An affinity
mask restricts a thread to selected online CPUs. CPU hotplug remains open.

## Process and job lifecycle

`kernel/task/execution.d` starts two initial tasks from `/boot/init.elf`. A task
with the bootstrap factory capability can spawn an independent static ELF by path
from the disk root. Two slots are shared by spawned children. Parent-bound,
generation-tagged handles support cancellation, polling for exit and reaping the
slot. Cancellation also works during a delegated page fault. The parent collects
the cancelled exit status through `processWait`. A child initially receives only
the console capability. Parent exit also stops its children.

When a child faults in an anonymous reservation, it blocks with a pending address,
access and one-use token. The parent can serve the fault or bind a sibling pager.
The designated pager can wait with a deadline and supply zeroes, a copy of a readable
page, or the contents of an immutable frame snapshot. The kernel maps a private frame
under the client's reservation permissions. A pager exit cancels its clients and
retires their outstanding fault tokens. Pager scope covers direct siblings and their
parent, with non-executable anonymous reservations. Arbitrary pager capabilities and
shared dataspace-backed mappings remain open work.

`kernel/task/process.d` and `kernel/job/manager.d` provide separate bounded models
for hosted contracts. Each modeled process owns at most one scheduler thread.
`kernel/job/manager.d` models queued/assigned/running/completed/failed/cancelled
jobs. Owner-scoped assignment, completion, cancellation and reaping prevent one
submitter from mutating another owner's job; `reapOwner` cancels queued or assigned
jobs and reclaims terminal records, but refuses to reclaim a running job.

## Files, devices and IO

`servers/storage/service.d` owns the persistent VirtIO block transport and DMA
pages. PCI discovery follows bridges configured by firmware and discovers the
VirtIO transport on downstream buses. The boot probe validates the EXT volume
and bootstrap ELF before selecting a disk. The polled transport disables INTx and
enables PCI bus mastering after publishing the queue. Skipped disks must acknowledge
reset and relinquish bus mastering before their DMA pages are released. MMIO and DMA resource claims for the selected
disk are registered with the device manager. VFS
sector requests pass through managed owner checks. Driver MMIO windows are retained
as supervisor mappings when firmware page tables are replaced. The transport uses
one synchronous, polled request at a time and keeps DMA buffers pinned on failure.
Flush uses the same device-owner checks and requires the host to advertise the
VirtIO flush feature.

VFS supports longest component-prefix mount routing, bounded RAM and disk mounts,
unmount checks, and a default EXT4 disk root. `/tmp` is a writable RAM mount.
Mount names must be new children of existing RAM directories (including `/`).
Mount changes are rejected while file descriptions exist; nested mounts must be
removed first. Disk parsers read FAT16/FAT32/NTFS/EXT2/EXT3/EXT4. FAT16/32
supports opt-in fixed-size overwrites of eligible files. Allocation, directory
mutation and journal replay remain open. `/data` is a separate persistent
store with 16 flat files of up to 2 KiB each and checksummed alternating copies.
RAM nodes are limited to 64 entries and 2 KiB per file and are lost on reboot.

`servers/vfs/session.d` gives each description an owner, independent offset,
read/write mode and generation-tagged handle. There are 32 global descriptions
and at most eight per owner. Closing an old handle cannot affect a reused slot.
File size and end-relative seek work across the supported mounts. An open file
cannot be removed through the session service. No Unix DAC,
per-user namespace or filesystem permission model is implemented yet.

`servers/device_manager/service.d` validates exclusive resource claims and tracks
registered/running/stopped/failed devices. Owners must quiesce hardware before
stopping or removing a driver; unregistering does not reset DMA hardware. The
manager checks IO ownership, method availability and completion lengths. An
impossible completion length marks the driver failed. Both bootstrap tasks receive
a console write capability. Task 2 can delegate read-only access to sectors in
the validated EXT root partition. `/data`, GPT metadata and other partitions are
outside that capability's range.

`kernel/task/services.d` dispatches the main VFS and device operations inside the
kernel. `/boot/root-reader.elf` runs the reused EXT parser in a child address
space, mounts through bounded sector reads, and serves reads from a private
IPC endpoint. Current clients exercise it separately from the legacy `file*`
syscalls. Its ELF image can occupy the first 40 KiB of the user aperture. A
guard page precedes the 16 KiB bootstrap stack.

On x86-64 a compatible VirtIO device routes the selected block queue's MSI-X
entry to the BSP. Notification delivery masks the entry and suppresses queue
notifications until explicit rearm. The BSP services interrupts from userspace
or from the scheduler's interrupt window with the execution lock released.
The IRQ signals completion activity, while the kernel still polls each IO
request. Generic IRQ binding, IOAPIC level interrupts, interrupt routing for
the other architectures, IOMMU isolation, and user-mode device drivers remain
open. See [native-abi.md](native-abi.md) and [l4sys.md](l4sys.md).

## Verification

Run `make test`, `make test-fs`, `make build-all`, and
`make check ARCH=all CPUS=4`. Generated logs and images belong in `build/`.
Use the following separate runs to require physical access outside the former
bootstrap RAM coverage:

```sh
python3 tools/qemu.py x86_64 --cpus 4 --memory-mib 4608 --require-ram-above 0x100000000
python3 tools/qemu.py aarch64 --cpus 4 --memory-mib 1536 --require-ram-above 0x80000000
python3 tools/qemu.py riscv64 --cpus 4 --memory-mib 1536 --require-ram-above 0xc0000000
python3 tools/qemu.py loongarch64 --cpus 4 --memory-mib 4608 --require-ram-above 0x100000000
```

Host tests cover demand allocation, zeroing, checked cross-page copies, protection,
release, handle ownership/generations, mount lifetime, process and job lifecycle,
owner-scoped job transitions, process exit codes and reaping, spinlock/mutex
ownership, MBR/GPT partition geometry, worker transitions and invalid driver
completions. The memory-backed block tests cover remounting `/data` and recovery
from a corrupted latest payload. Filesystem tests use actual mkfs fixtures and malformed
metadata for all six supported disk formats.

Each architecture's QEMU test boots real UEFI and executes isolated D user code.
It requires actual demand faults, private ELF data, zero-filled BSS and private heap contents across context switches,
stack/heap IO, EXT4 reads after MMU replacement, writable RAM file operations,
permission errors without offset consumption, timeout progress with no runnable
peer, privilege-fault containment and illegal-instruction containment. Final
accounting covers user images, stacks, anonymous frames, page tables, frame snapshots,
and file descriptions. Separate ELFs exercise factory permissions, slot reuse, pager
binding, snapshot rights and revocation, and cancellation on pager or parent exit.
SMP tests dispatch jobs to every auxiliary CPU and migrate a user task between CPU 0
and 1 while downgrading, releasing and remapping a previously accessed page. Two
child runs populate a writable translation on both CPUs, downgrade on one CPU,
and verify that a direct write on the other CPU terminates the child. A separate
shared-frame probe uses a private IPC endpoint to coordinate two address spaces
that map the same physical frame on separate CPUs. A single capability revocation
causes both readers to fault. Separate checks cover local unmap, branch revocation,
and hardware write denial. The guest also requires a remote IPI acknowledgment.
