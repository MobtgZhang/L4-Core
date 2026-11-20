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
- `fileCreate(pathPointer, pathBytes, kind)` creates a RAM node; directory is 1,
  regular file is 2. Existing names return busy; disk writes are unsupported.
- `fileRemove(pathPointer, pathBytes, 0)` removes a RAM node, subject to open-file
  and directory/mount lifetime checks.
- `deviceRead(capability, outputPointer, bytes)` reads from a permitted device.
- `deviceWrite(capability, inputPointer, bytes)` writes to a permitted device.

`uname(outputPointer, 325, 0)` (operation 22) copies `UtsName`: five 65-byte
NUL-terminated ASCII fields (`sysname`, `nodename`, `release`, `version_`,
`machine`). It returns zero on success, rejects a different wire size or a
nonzero reserved argument, and validates the entire destination before copying.
The machine name is selected in `arch/target.d`; other fields are common kernel
identity. This is a native interface, not the Linux syscall ABI.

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
