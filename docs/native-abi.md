# Native ABI version 1

`abi/native.d` defines fixed syscall numbers and error codes. Appending operations
does not change existing numbers or register layouts. `abiVersion` returns 1;
unsupported operations return `-Result.unsupported`. All results are signed
64-bit values: nonnegative success values or negative `Result` values. This is
the project's Native ABI, independent of L4Re.

`runtime/native/syscall.d` provides D wrappers. `arch/<target>/user.S` owns trap
instructions and calling conventions. User entry initially receives its task ID
through the architecture entry stub. The three argument registers are `rdi/rsi/rdx`
with operation in `rax` on x86-64 (`int 0x80`), `x0/x1/x2` with operation in `x8`
on AArch64 (`svc`), `a0/a1/a2` with operation in `a7` on RISC-V (`ecall`), and
`a0/a1/a2` with operation in `a7` on LoongArch64 (`syscall`). Return values occupy
`rax/rsi/rdx`, `x0/x1/x2`, or `a0/a1/a2`: result, received word, reply token.

Operations 0–9 retain their original meanings: yield, console write, exit,
ABI version, IPC send, receive, call, reply, capability derive and revoke.
IPC endpoints are capability-checked; reply tokens are single-use and bound to
the receiving thread. Timeout 0 waits indefinitely; positive timeouts are relative
100 Hz scheduler ticks. Cancellation removes queued send/receive/reply state.
The initial shared endpoint selector is `0x1_0000_0001`; the initial console
write selector is `0x1_0000_0002`. These are bootstrap assignments, not global
permissions to arbitrary kernel objects.

Operations 38–41 transfer a fixed-size Native `Message` with up to eight untyped
words. The 72-byte structure is aligned to eight bytes and stores a 32-bit word
count, a 32-bit opaque label, and eight 64-bit words. The kernel clears unused
words before delivery.

- `ipcSendMessage(endpoint, messagePointer, timeout)` copies in a request and sends it.
- `ipcReceiveMessage(endpoint, messagePointer, timeout)` delivers an incoming message to a writable buffer.
- `ipcCallMessage(endpoint, messagePointer, timeout)` copies in the request and replaces it with the reply on success.
- `ipcReplyMessage(replyToken, messagePointer, 0)` copies in the reply and consumes the token on delivery.

Receive and call validate the full output range before entering the rendezvous.
Timeout or cancellation leaves that buffer unchanged. A successful receive returns
its reply token in the same register as operation 5. A legacy receiver gets only
the first word, or zero for an empty message. A legacy sender or replier delivers
a one-word, label-zero message to an extended receiver. Rights and deadlines use
the same endpoint rules as the original operations.

Operations 10–22 add runtime management and system identity:

- `memoryReserve(pages, access, 0)` returns an anonymous region's base address.
  Access is `MemoryAccess.read` (1), optionally ORed with `write` (2).
  Executable anonymous regions, zero pages, and invalid flag bits are rejected.
- `memoryRelease(base, 0, 0)` releases a complete owned anonymous region.
- `memoryProtect(base, access, 0)` changes a complete region's permissions.
  Initial image and stack mappings cannot be changed through this operation.
- `fileOpen(pathPointer, pathBytes, mode)` returns an owner-bound description.
  Mode is `FileMode.read` (1), `write` (2), or both (3). Opening does not create.
- `fileRead(handle, outputPointer, bytes)` returns bytes read and advances offset.
- `fileWrite(handle, inputPointer, bytes)` returns bytes written and advances offset.
- `fileSeek(handle, absoluteByteOffset, 0)` sets the description's offset.
- `fileClose(handle, 0, 0)` closes one description and invalidates its handle.
- `fileCreate(pathPointer, pathBytes, kind)` creates a node on `/tmp` or `/data`.
  Directory is 1 and regular file is 2. `/data` accepts only regular files.
- `fileRemove(pathPointer, pathBytes, 0)` removes a node from a writable mount,
  subject to open-file and directory/mount lifetime checks.
- `deviceRead(capability, outputPointer, bytes)` reads from a permitted device.
- `deviceWrite(capability, inputPointer, bytes)` writes to a permitted device.

`uname(outputPointer, 325, 0)` (operation 22) copies `UtsName`: five 65-byte
NUL-terminated ASCII fields (`sysname`, `nodename`, `release`, `version_`,
`machine`). It returns zero on success, rejects a different wire size or a
nonzero reserved argument, and validates the entire destination before copying.
The machine name is selected in `arch/target.d`; other fields are common kernel
identity. This is a native interface, not the Linux syscall ABI.

Operations 23–26 manage children and delegated anonymous faults:

- `processSpawn(factory, pathPointer, pathBytes)` returns zero and puts a child
  handle in the received-word register. The initial task's factory selector is
  `0x1_0000_0003`. The path resolves against the read-only disk root and must name
  a static ELF that fits the target's bootstrap mapping window.
- `processWait(child, 0, 0)` returns `-Result.wouldBlock` until the child's
  context has been reclaimed. Success puts the sign-extended exit code in the
  received-word register and consumes the handle. A nonzero second argument
  blocks for up to that many ticks. On timeout the call returns
  `-Result.cancelled` and leaves the child handle valid.
- `pagerPoll(child, 0, 0)` returns `-Result.wouldBlock` if there is no pending
  fault. Success puts the aligned fault address in the received-word register
  and `MemoryAccess` in the reply-token register. Polling leaves the fault pending.
- `pagerResolve(child, pageAddress, access)` accepts a matching pending fault from
  the bound pager. On success the kernel maps a zeroed frame and the child can retry
  the original instruction.

Operations 27–28 delegate a capability to a live child:

- `capOffer(child, selector, rights)` requires `Rights.grant` and a nonempty
  subset of the source rights. One offer may be pending per child.
- `capTake(0, 0, 0)` installs the offered capability and returns its child-local
  selector in the received-word register. An empty inbox returns `-Result.wouldBlock`.
  Revoking the source before acceptance makes the offer stale. A full recipient
  space returns `-Result.exhausted` and retains the offer for retry.

After acceptance the source and recipient slots share a derivation tree. Revoking
the source, or reclaiming the sender's space on exit, invalidates descendants in
both spaces. Reclaiming the recipient unlinks its capabilities and preserves slot
generations for later children. Delegation is limited to direct parent-to-child
relationships and uses separate calls from IPC.

Operations 29–30 inspect a file description and position it relative to EOF:

- `fileSize(handle, 0, 0)` returns the logical size in bytes without changing the
  description offset. A size greater than `long.max` returns `-Result.overflow`.
- `fileSeekEnd(handle, signedDisplacement, 0)` sets the absolute offset to logical
  size plus the signed 64-bit displacement and returns zero. A negative final
  offset returns `-Result.invalid`. Unsigned overflow returns `-Result.overflow`.
- Both calls check ownership and generation. A failed call preserves the offset.

`processCancel(child, 0, 0)` (operation 31) stops a live child owned by the caller,
including a child suspended on IPC or a delegated page fault. If the child is
running remotely, cancellation waits for that CPU to switch back to the kernel
address space and discard the user translations. It starts normal task cleanup
and returns zero. `processWait` collects the sign-extended
`-Result.cancelled` exit status. A stopped or stale child returns `-Result.stale`
from `processCancel`.

Operations 32–34 let a designated pager wait for faults and supply page content.

- `pagerWait(child, timeoutTicks, 0)` blocks until that child faults or exits.
  With child zero it waits for any client bound to the caller. An individual
  client exit cancels a child-specific wait.
  Zero selects no deadline. A fault returns positive `MemoryAccess`, the aligned
  child address in the received-word register, and an opaque fault token in the
  reply-token register. A deadline or child exit returns `-Result.cancelled`.
  A timeout leaves the child and its reservations intact.
- `pagerSupply(child, token, sourcePage)` resolves that exact pending fault. With
  child zero the kernel finds a fault by token among clients bound to the caller.
  Source zero requests a zero-filled page. Otherwise the address must be an
  aligned readable 4 KiB page in the pager's address space. The kernel
  copies its contents into a private frame with the child's reservation rights.
  A failed copy leaves the fault pending. A successful supply consumes the token.
  A token for an earlier fault cannot supply a later fault or a reused child slot.
- `pagerBind(child, pagerChild, 0)` lets the parent bind a live sibling process
  as the child's pager. Pager child zero restores the parent as handler. Only the
  current pager may resolve faults. Pending faults prevent rebinding. A successful
  rebind cancels a matching child-specific wait in the old pager. Self-binding and
  binding cycles are rejected. The kernel cancels bound clients when their pager exits.

`cpuAffinity(mask, 0, 0)` (operation 35) sets the calling thread's affinity and
returns the logical CPU at syscall entry in the received-word register and the
online CPU mask in the reply-token register. A zero mask queries those values
without replacing affinity. An offline CPU bit returns `-Result.invalid`.

- `frameSnapshot(sourcePage, 0, 0)` (operation 36) copies a readable aligned page
  into an immutable 4 KiB frame and returns a capability in the received-word
  register. The root selector has read, grant and control rights. At most 16
  snapshots exist system-wide. Revoking the root or stopping its owner revokes
  derived selectors and releases the frame.
- `pagerSupplyFrame(child, token, selector)` (operation 37) requires a live frame
  selector with read rights. It copies the frame into a private page and consumes
  the fault token after a successful mapping. Child zero uses token-based lookup.
  Revoking the snapshot capability does not unmap private pages already copied.
- `frameMap(selector, 0, 0)` (operation 42) maps the immutable snapshot read-only
  and non-executable into one of eight per-process slots. The selector needs
  read rights. Success places the mapped virtual address in the received-word
  register. `frameUnmap(address, 0, 0)` (operation 43) removes that mapping and
  leaves its capability valid.
- Revoking a selector removes every mapping made through that selector or a
  derived selector. The kernel quiesces a remote CPU using the affected address
  space before clearing its page-table entries and reclaiming the backing frame.
- `endpointCreate(factory, 0, 0)` (operation 44) creates an independent
  rendezvous queue. It requires a factory selector with control rights and
  returns a read/write/grant/control selector in the received-word register.
  Up to eight dynamic endpoints can coexist. Only selectors with read rights
  can receive. Only selectors with write rights can send or call. Root
  revocation or owner exit invalidates derived selectors and cancels queued
  operations and calls awaiting a reply on that endpoint. IPC authorized before
  a non-root revocation stays pending until completion, timeout or cancellation.

Operations 45–46 provide one coalesced notification from the x86-64 VirtIO
block queue when a compatible MSI-X route is available. Bootstrap task 2
receives selector `0x1_0000_0004` with read and control rights.

- `irqRearm(selector, 0, 0)` enables queue notifications. It returns
  `-Result.busy` while armed or while a delivered notification is unread.
- `irqWait(selector, timeout, 0)` consumes a notification or waits for up to
  `timeout` ticks. A zero timeout polls, and an unarmed empty IRQ returns
  `-Result.wouldBlock`. A timeout returns `-Result.cancelled` and leaves the
  source armed. Success returns zero. The kernel masks the source on delivery.
- The selector cannot be delegated because it lacks grant rights. Revocation or
  owner exit masks the source and discards outstanding notifications. An absent
  or revoked selector returns `-Result.stale`.

Operations 47–48 provide read-only access to the validated EXT root partition.
Bootstrap task 2 receives selector `0x1_0000_0005` when a partition was selected.
It carries read, grant and control rights. A child can receive an attenuated
read-only selector using `capOffer` and `capTake`.

- `blockSectors(selector, 0, 0)` returns the number of 512-byte sectors in the
  partition.
- `blockRead(selector, sector, destination)` reads exactly 512 bytes and
  returns zero. The sector index is relative to the partition. An out-of-range
  sector is rejected. The kernel verifies the writable destination range before
  submitting IO. Ordinary capability revocation invalidates delegated selectors.
- `/boot/root-reader.elf` mounts the partition and serves Native IPC. A `read`
  request (label `1`) holds the file offset in word 0, the path length in word 1,
  and up to 48 path bytes in words 2–7. A reply uses `Result` as the label and,
  on success, returns the byte count in word 0 and up to 56 data bytes in the
  remaining words. A `stop` request (label `2`) has no words and stops the
  service after replying. Keep its write selector with the bootstrap client.

`pagerReject(child, token, 0)` (operation 49) lets the bound pager explicitly
deny a pending fault. Child zero selects a client by reply token. Success
terminates the client with exit status `-Result.denied` and consumes the token.
A stale token cannot affect the client or a subsequent fault.

Console `write(pointer, bytes, 0)` uses the initial console capability and the
same checked IO path. Device offsets are currently zero; seekable byte offsets
belong to file descriptions. Every transfer is limited to 512 bytes. Paths are
explicit nonempty byte strings shorter than 128 bytes, absolute and canonical;
NUL/control characters, dot components, repeated/trailing separators and backslash
are rejected. Strings need no terminator. Empty data transfers consume no bytes;
pointer ownership is checked for every nonempty transfer.

Handles are opaque and generation-tagged. Use the wrappers rather than relying
on their encoding. File handles are additionally bound to the calling task;
capabilities enforce object kind and granted rights. File destinations are checked
before IO consumes offsets. Buffer validation may commit anonymous pages before
a later service error; such pages remain owned by the process and are reclaimed
on release or exit. Runtime bounds, concurrency and current implementation limits
are documented in [runtime-management.md](runtime-management.md).
