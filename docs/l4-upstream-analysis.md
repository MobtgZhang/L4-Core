# L4 upstream analysis

Source review for L4-Core. The implications and test gates below are proposals.

| Upstream | Reviewed commit |
| --- | --- |
| Fiasco | [`736edb6cab841464bfec083f91a2bc86631ae549`][fiasco] |
| L4Re core | [`4321dea8b9bd4e6fa253262503fb0e91f61d8941`][l4re] |
| L4Re bootstrap loader | [`ea706395fd90eb9dd2ac3a2d1099966fee985d34`][bootstrap] |

## Scheduler

Fiasco's `Scheduler::sys_run` validates scheduler parameters, resolves the thread
capability, selects a CPU from the requested set, and passes the parameters to
`Thread::migrate`. `Context::schedule` uses the CPU lock and the current CPU's
ready queue, discarding entries whose thread state is no longer ready. In the
fixed-priority queue, `Ready_queue_fp::next_to_run` selects the front of the
highest-priority list. `Timeslice_timeout::expired` requeues the scheduling
context in its ordinary expiry path. [Scheduler][sched-run] · [Dispatch][schedule]
· [Fixed-priority queue][ready-queue] · [Timeslice expiry][timeslice]

- **Implication.** Define ready, running, blocked and migrating ownership before
  enabling cross-CPU scheduling. Wakeups, expiry and affinity changes should
  preserve a single runnable queue membership and a single execution owner.
- **Test gate.** With fixed priorities and equal quanta, trace a higher-priority
  wakeup preempting a lower-priority runner, rotation between equal-priority CPU
  hogs, and a blocked thread becoming runnable once. In an SMP run with pinned
  workers, change a runnable thread's allowed CPU while wakeups occur. Require
  execution on the permitted CPU after handoff and zero overlapping execution of
  the same thread. Compare ordering and affinity, allowing timer jitter.

## CPU TLB and address-space lifetime

`Mem_space::switchin_context` marks a non-kernel space as used before making it
current. On configurations requiring cross-CPU invalidation,
`Auto_tlb_flush::do_flush_cpu` orders page-table updates before sampling affected
CPUs, intersects that set with TLB-enabled CPUs, and invokes synchronous
`Cpu_call::cpu_call_many`. `Auto_tlb_flush` tracks CPU and IOMMU invalidation
separately. The architecture-specific synchronization and TLB operations are
behind the memory-space interface. [Switch-in][switchin] · [Flush batch][flush]
· [Synchronous CPU call][cpu-call] · [RISC-V ordering hook][riscv-tlb]

- **Implication.** Define revocation completion at the point where old
  translations can no longer be used. Treat activation racing with invalidation,
  and page-table or frame reclamation after invalidation, as parts of the same
  lifetime contract.
- **Test gate.** Prime the same virtual address on two CPUs. After downgrade or
  removal completes, require a write denial or translation fault on both CPUs
  as appropriate. Remap the address to a page with a different marker and require
  both CPUs to read the new marker. Repeat while the second CPU switches into
  the space and repeat with address-space ID reuse where the port supports IDs.
  Use a single-CPU baseline and gate SMP support on a real guest shootdown run.

## Pager and fault IPC

`Thread::handle_page_fault` handles sigma0 specially and can attempt a one-shot
fault trampoline before using the configured pager for a user fault.
`Thread::handle_page_fault_pager` resolves that pager capability and invokes it
with the encoded fault address, saved instruction pointer and a receive window
for a mapping. `L4::Pager::page_fault` specifies the write bit and makes the
instruction-fetch indication implementation-defined. On MMU builds, Moe's
`Region_handler::map` drops write permission for a read fault and obtains the
mapping from the region's dataspace. [Fault dispatch][fault] · [Fault IPC][fault-ipc]
· [Pager ABI][pager] · [Moe region mapping][region]

- **Implication.** Specify the authority to answer a fault, the access and range
  a reply may authorize, and how teardown retires a blocked fault. A clear
  instruction-fetch bit is insufficient to classify a fault as a data access.
- **Test gate.** Resolve one permitted read fault and one permitted write fault
  and verify instruction retry and the resulting rights. Exercise a forbidden
  write, an out-of-region mapping reply and pager or client exit during a pending
  fault. Require that unauthorized mappings stay absent and that the selected
  cancellation or termination outcome completes within the test deadline.

## IRQ and DMA

- Fiasco's `Irq_sender::_hit_level_irq` masks and acknowledges the line before
  queuing delivery to a bound thread. `_hit_edge_irq` has a separate pending and
  masking path. The IRQ protocol's `Eoi` operation can unmask, and L4Re's receive
  and wait helpers already include an unmask. A synthetic `l4_irq_trigger`
  exercises the IRQ object interface. [Level and edge paths][irq-hit]
  · [IRQ protocol][irq-protocol] · [L4Re helpers][irq-api]
- L4Re's `Dma_space::map` gives a device address for a dataspace range and holds
  the backing memory pinned while mapped. A physical association returns
  physical addresses. The pinned API deprecates the transfer-direction argument
  and ignores it. Moe's `Dma_space::op_map` derives mapping rights from the
  dataspace and supplied capability. VT-d's `Dmar_space::tlb_flush_current_cpu`
  waits for domain IOTLB invalidation through the Intel IOMMU queue.
  [DMA contract and direction][dma-api] · [Physical association][dma-phys]
  · [Moe mapping][moe-dma] · [VT-d invalidation][dmar]

**Implication.** Define separate completion points for device service, IRQ
rearming, DMA quiescence and translation invalidation. Handle platform cache
maintenance according to the device's coherency contract. A CPU unmap alone
cannot establish that DMA backing is ready for reuse.

**Test gates.** First verify IRQ object binding, delivery and wait timeout using
a synthetic trigger. Then use an actual device to test an asserted level, service
and rearm, a second assertion, and edge delivery under the declared coalescing
policy. For DMA, run a data round trip through the device address, complete or
quiesce transfers, unmap, and verify isolation after backing reuse in an
IOMMU-enabled configuration. Exercise physical-address DMA separately and require
a noncoherent target or suitable model for cache-maintenance coverage.

L4-Core now exercises the mask, deliver, consume and rearm lifecycle using
a VirtIO MSI-X queue on x86-64. Its Native IRQ object has a single bootstrap
owner, explicit rearm and a single pending notification. The Fiasco paths
above describe L4 IRQ IPC, dynamic binding and level-triggered delivery.

## User-Space Root Reads

L4Re's `Ns_dir::get_ds` looks up a path via a namespace capability. Its
`Ds_file::preadv` attaches a dataspace through the region manager with rights
derived from the file access mode. The L4-Core root reader currently delegates
a partition-scoped block capability to an EXT parser process and exchanges
small buffers over Native IPC. Namespace capabilities and dataspace-backed file
mapping remain separate milestones. [Namespace lookup][vfs-ns] · [Dataspace reads][vfs-ds]

## Bootstrap and initial authority

The upstream bootstrap loader's `startup` reserves ELF load regions and exits
boot services at the platform boundary. It constructs module information, loads
the kernel and available initial tasks, fills KIP boot information, then
finalizes regions and writes KIP memory descriptors before kernel entry. Fiasco's
`init_std_workload` starts sigma0 and, when a root entry is supplied, creates the
boot task with a pager gate to sigma0. [Bootstrap handoff][startup]
· [Initial tasks and capabilities][workload]

Sigma0's `init` derives its memory setup from the KIP and enters `pager()`. Moe
initializes the boot filesystem and namespace before starting its configured
initial program, which defaults to `rom/ned`. Ned's `Loader:startv` builds a
child environment with explicit and default capability entries before
`App_env:start` calls `exec`. [Sigma0 initialization][sigma0] · [Moe default][moe-default]
· [Moe startup][moe-start] · [Ned child environment][ned]

- **Implication.** Treat the loader-to-kernel and kernel-to-root handoffs as
  explicit contracts for module identity, input lifetime and initial authority.
  Record when each consumer can first run and which capabilities it receives.
- **Test gate.** Record ordered boot milestones through first child execution
  and verify the child's expected capability inventory. Use disposable fixtures
  with an absent optional module and an absent or malformed required module.
  Require the documented fallback or an attributed stage failure and ensure a
  failed handoff never launches the affected child.

## Differential testing

Fiasco's `Mapdb_util_test::test_map_util` asserts mapping properties such as
page order, physical target and rights, and emits mapping-tree snapshots.
`config_map_util` compares tagged output with an expected fixture. The unit test
framework documents architecture-specific expected files. These fixtures provide
an upstream mapping oracle and a pattern for additional behavioral probes.
[Mapping test][map-test] · [Tagged fixture configuration][map-config]
· [Fixture selection][test-framework]

- Run equivalent small probes against the pinned upstream and L4-Core through
  separate adapters. Record each revision, architecture, build configuration,
  guest machine, CPU count and feature set. Use one-vCPU runs for baseline
  semantics and multi-vCPU runs for the affinity and invalidation gates.
- Compare normalized outcomes such as runnable order, allowed CPU set, fault
  access and reply outcome, mapping rights, IRQ rearm, DMA visibility and boot
  milestones. Normalize run-dependent addresses and timestamps while preserving
  event order, aliases and address equality within each trace.
- Require a completion marker and deadline for each probe. Record an explicit
  expected outcome and rationale for each intended ABI or policy difference.
  Report unavailable features as untested and retain raw traces for unexpected
  differences. Use the checked-in mapping fixtures for upstream comparison until
  a corresponding local probe exists.

[fiasco]: https://github.com/l4re/fiasco/commit/736edb6cab841464bfec083f91a2bc86631ae549
[l4re]: https://github.com/l4re/l4re-core/commit/4321dea8b9bd4e6fa253262503fb0e91f61d8941
[bootstrap]: https://github.com/l4re/bootstrap/commit/ea706395fd90eb9dd2ac3a2d1099966fee985d34
[sched-run]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/scheduler.cpp#L63-L116
[schedule]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/context.cpp#L956-L1011
[ready-queue]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/ready_queue_fp.cpp#L100-L126
[timeslice]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/timeslice_timeout.cpp#L35-L49
[switchin]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/mem_space.cpp#L596-L615
[flush]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/map_util.cpp#L164-L231
[cpu-call]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/cpu_call.cpp#L190-L211
[riscv-tlb]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/riscv/mem_space-riscv.cpp#L508-L540
[fault]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/thread-pagefault.cpp#L10-L61
[fault-ipc]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/thread-ipc.cpp#L243-L303
[pager]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4sys/include/pager#L78-L129
[region]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/moe/server/src/region.cc#L77-L110
[irq-hit]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/irq.cpp#L1011-L1094
[irq-protocol]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/irq.cpp#L327-L342
[irq-api]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4sys/include/irq.h#L132-L216
[vfs-ns]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4re_vfs/include/impl/ns_fs_impl.h#L54-L84
[vfs-ds]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4re_vfs/include/impl/ds_file_impl.h#L64-L92
[dma-api]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4re/include/dma_space#L32-L71
[dma-phys]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/l4re/include/dma_space#L80-L91
[moe-dma]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/moe/server/src/dma_space.cc#L677-L744
[dmar]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/ia32/dmar_space.cpp#L340-L349
[startup]: https://github.com/l4re/bootstrap/blob/ea706395fd90eb9dd2ac3a2d1099966fee985d34/server/src/startup.cc#L988-L1141
[workload]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/kern/std_workload.cpp#L54-L140
[sigma0]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/sigma0/server/src/init.cc#L58-L93
[moe-default]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/moe/server/src/main.cc#L229
[moe-start]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/moe/server/src/main.cc#L477-L542
[ned]: https://github.com/l4re/l4re-core/blob/4321dea8b9bd4e6fa253262503fb0e91f61d8941/ned/server/src/ned.lua#L261-L315
[map-test]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/test/utest/mapdb/test_map_util.cpp#L113-L261
[map-config]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/test/utest/mapdb/config_map_util#L1
[test-framework]: https://github.com/l4re/fiasco/blob/736edb6cab841464bfec083f91a2bc86631ae549/src/test/utest/framework/README.md#L265-L287
