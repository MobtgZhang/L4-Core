# Native runtime management

The same D/BetterC policies run on x86-64, AArch64, RISC-V64 and LoongArch64.
`arch/<target>/machine.d` owns saved registers, privilege transitions, interrupts
and initial page-table construction. `arch/<target>/memory.d` encodes leaf entries
and synchronizes the local TLB. Common modules never encode CPU registers or PTEs.

## Memory and task lifetime

`kernel/memory/physical.d` tracks UEFI conventional RAM and exact allocation
ownership. Boot allocations remain reserved. `kernel/memory/space.d` owns each
process's anonymous regions and committed frames. A permitted translation fault
allocates and maps a zeroed frame immediately for an initial task, or suspends a
spawned child while its parent handles the fault. Invalid addresses and permission
faults terminate the faulting user task. Anonymous memory cannot be executable.

Each user process maps static ELF segments within seven pages at the bootstrap
address, with a separate RW/NX stack page, guard pages and a bounded anonymous
aperture in the same leaf table. The loader reads a static ELF of at most 64 KiB
from EXT4, checks the target architecture, denies writable-executable segments,
and zeroes BSS. Limits are 16 regions and 64 anonymous pages per process. A
protection change covers a complete region and release takes its exact base.
Unmapping and TLB invalidation precede frame reuse. Exit and fatal user exceptions
release image, user-stack and anonymous frames along with file handles. Page tables
and kernel stacks are also released once execution has switched away from them.

Checked IO validates the entire range, resolves lazy pages, and copies through
owned physical mappings. It never dereferences arbitrary user virtual pointers
in supervisor mode. File reads validate destinations before advancing offsets.
The two initial tasks share virtual addresses but have separate physical frames.
Kernel entries and filesystem/driver operations are serialized on the boot CPU.

`kernel/task/execution.d` provides common scheduling, capability and IPC policy.
The platform timer preempts user execution at 100 Hz. When every user task is
blocked, `kernel/task/idle.d` polls the monotonic clock and expires IPC deadlines.
This bootstrap idle loop runs with interrupts masked; interrupt-driven devices
will need an interruptible idle context. CPU faults from user execution are
contained to the task; supervisor faults remain fatal diagnostics.

## Page tables

Every port builds four-level address translation. x86-64 and AArch64 use their
native four-level tables (PGD/PUD/PMD/PTE). RISC-V uses Sv48 with PGD/PUD/PMD/PTE,
SATP mode 9 and a user aperture at 4 GiB. LoongArch uses PGD/PUD/PMD/PTE with
shifts 39/30/21/12, `PWCTL0` describing the PTE/PMD/PUD fields and `PWCTL1`
encoded as `39 | 9 << 6`; its refill handler walks `lddir 3`, `lddir 2`,
`lddir 1`, then `ldpte`. Leaf updates are architecture-local and immediately
synchronize the local TLB or SATP mapping. Supervisor IO windows are installed as
physical mappings so they survive replacement of the firmware page table.

## Synchronization

`kernel/sync.d` provides the common primitives. `SpinLock` uses a CAS transition
from free to held and release is publish/acquire; `Mutex` additionally records an
owner identity, so an unlock by another task returns `denied`. `kernel/smp/manager.d`
re-exports `SpinLock` for AP coordination, and `kernel/smp/work.d` uses the same
primitives for mailbox publication. The bootstrap CPU still serializes allocator,
scheduler and service state, so these locks do not turn kernel services into
independent concurrent user processes.

## SMP

CPU topology, startup mechanisms and spin-loop instructions live in `arch/`.
`kernel/smp/manager.d` tracks discovery/start/acknowledgement. After startup APs
consume `kernel/smp/work.d` mailboxes, rather than parking permanently. The pool
supports at most 64 CPUs, one outstanding job per auxiliary CPU, generation-tagged
tickets, completion results and acknowledged idle-worker shutdown.

Coordinators can submit, cancel and collect work through a per-mailbox lock. Each AP
is its mailbox's sole consumer. Release/acquire operations publish job arguments,
completion values and writes performed by a job. Cancellation succeeds only before
the worker starts the job. The argument must remain valid until cancellation or
collection succeeds. The caller supplies independent work and must
serialize access to shared state. User processes still execute on the boot CPU;
there is no process migration, cross-core user scheduling, TLB shootdown or CPU
hotplug. Worker jobs must not enter the boot CPU's scheduler, allocator or services.

## Process and job lifecycle

`kernel/task/execution.d` starts two initial tasks from `/boot/init.elf`. A task
with the bootstrap factory capability can spawn an independent static ELF by path
from the disk root. Two slots are shared by spawned children. Parent-bound,
generation-tagged handles support polling for exit and reaping the slot. A child
initially receives only the console capability. Parent exit also stops its children.

When a child faults in an anonymous reservation, it blocks with a pending address
and access pair. The parent polls and resolves the specific fault. The kernel still
allocates and zeroes the frame and checks its mapping permissions. User-copy IO can
commit valid backing pages synchronously. General user-owned frame mapping and
asynchronous fault notification remain open work.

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
and bootstrap ELF before selecting a disk. Skipped disks must acknowledge reset
before their DMA pages are released. MMIO and DMA resource claims for the selected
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
removed first. Disk parsers support FAT16/FAT32/NTFS/EXT2/EXT3/EXT4 **read-only**.
There is no disk mutation or journal replay. RAM nodes are limited to 64 entries
and 2 KiB per file; RAM data is lost on reboot. These are explicit bootstrap limits.

`servers/vfs/session.d` gives each description an owner, independent offset,
read/write mode and generation-tagged handle. There are 32 global descriptions
and at most eight per owner. Closing an old handle cannot affect a reused slot.
An open RAM file cannot be removed through the session service. No Unix DAC,
per-user namespace or filesystem permission model is implemented yet.

`servers/device_manager/service.d` validates exclusive resource claims and tracks
registered/running/stopped/failed devices. Owners must quiesce hardware before
stopping or removing a driver; unregistering does not reset DMA hardware. The
manager checks IO ownership, method availability and completion lengths. An
impossible completion length marks the driver failed. Initial user tasks receive
only a write capability for the system console; no raw-disk capability is granted.

`kernel/task/services.d` dispatches VFS and device operations inside the kernel.
Independent user processes for these services, IRQ- and IOMMU-backed driver
isolation, and an L4Re Runtime remain open work. The single-word C IPC interface
is documented in [l4sys.md](l4sys.md).

## Verification

Run `make test`, `make test-fs`, `make build-all`, and
`make check ARCH=all CPUS=4`. Generated logs and images belong in `build/`.
Host tests cover demand allocation, zeroing, checked cross-page copies, protection,
release, handle ownership/generations, mount lifetime, process and job lifecycle,
owner-scoped job transitions, process exit codes and reaping, spinlock/mutex
ownership, MBR/GPT partition geometry, worker transitions and invalid driver
completions. Filesystem tests use actual mkfs fixtures and malformed
metadata for all six supported disk formats.

Each architecture's QEMU test boots real UEFI and executes isolated D user code.
It requires actual demand faults, private ELF data, zero-filled BSS and private heap contents across context switches,
stack/heap IO, EXT4 reads after MMU replacement, writable RAM file operations,
permission errors without offset consumption, timeout progress with no runnable
peer, privilege-fault containment and illegal-instruction containment. Final
accounting covers user images, stacks, anonymous frames, page tables, kernel
stacks, and file descriptions. A separate child ELF exercises factory permissions,
slot reuse, parent-mediated faults and cleanup after the parent exits. AP tests
dispatch jobs concurrently to every auxiliary CPU and validate results.
