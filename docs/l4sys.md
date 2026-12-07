# L4Sys one-word IPC adapter

The freestanding C header is `runtime/l4sys/include/l4/sys/ipc.h`. The adapter
is implemented in D in `runtime/l4sys/ipc.d` and invokes `Syscall.ipcCall`.
Build a caller with `-Iruntime/l4sys/include` and link the adapter, Native syscall
wrappers and the target's `user.S` into a Native ELF.

The supported request has label 0, one untyped word, no typed items, no tag
flags and `L4_IPC_NEVER`. Pass a Native endpoint capability and a caller-owned
`l4_utcb_t` object. Store the request in `l4_utcb_mr_u(utcb)->mr[0]`. On success
that slot contains the reply and the returned tag reports one word. Unsupported
tag and timeout combinations return an error tag with `L4_IPC_SEABORTED` before
entering the kernel. Stale selectors and insufficient rights return
`L4_IPC_ENOT_EXISTENT`. The error mapping is local to this adapter.

The tag encoding and call signature were checked against `l4re/l4re-core` commit
`4321dea8b9bd4e6fa253262503fb0e91f61d8941`. The adapter uses a local two-word UTCB
and Native capability selectors. Fiasco binary ABI, the upstream header package,
typed items, labels, finite or phase-specific timeouts, and L4Re Runtime services
remain outside this implemented subset.

`tests/userspace/l4sys.c` is built separately with each target C compiler. The
reference QEMU matrix exercises a call to a Native server and checks rejection
of unsupported labels, typed items, timeouts, and insufficient rights. A
differential run of the example against Fiasco/L4Re remains outstanding.
