# L4Sys IPC source adapter

The freestanding C header is `runtime/l4sys/include/l4/sys/ipc.h`. The D adapter
in `runtime/l4sys/ipc.d` uses Native message syscalls. Build the client and server
with `-Iruntime/l4sys/include` and link the adapter, Native syscall wrappers and
the target's `user.S` into each Native ELF.

The supported request has a signed 32-bit label, zero to eight untyped words,
no typed items and no tag flags. Pass a caller-owned `l4_utcb_t` object or the
current task's `l4_utcb()`. Only the received words replace message registers.

- `l4_ipc_call` takes a Native endpoint selector and supports `L4_IPC_NEVER`.
- `l4_ipc_send` takes an endpoint selector and accepts positive relative send
  timeouts and `L4_IPC_NEVER`.
- `l4_ipc_wait` receives on one endpoint selected with `l4core_ipc_listen`.
  It accepts positive relative receive timeouts and `L4_IPC_NEVER`. The optional
  source-label output is zero because Native endpoints hold no source label.
- `l4_ipc_reply` accepts `L4_INVALID_CAP` and `L4_IPC_NEVER`. It consumes the
  implicit reply authority acquired by a successful wait.

Finite timeouts round up to 100 Hz scheduler ticks and include one extra tick
for alignment. Expiry returns `L4_IPC_SETIMEOUT` or `L4_IPC_RETIMEOUT`.
Unsupported input returns `L4_IPC_SEABORTED`. Stale selectors and insufficient
rights return `L4_IPC_ENOT_EXISTENT`.

The tag encoding, call signature and UTCB blocks follow `l4re/l4re-core` commit
`4321dea8b9bd4e6fa253262503fb0e91f61d8941`. AMD64, AArch64 and RV64 use a
1024-byte layout with 63 MRs at offset 0, a descriptor and 58 BRs at offset 512,
and TCRs at offset 984. The LoongArch64 adapter uses the same layout. `l4_utcb()`
returns aligned, private storage in the Native ELF of the single-threaded task.
It needs no architecture-specific UTCB pointer register. The IPC adapter uses
up to eight MRs and the TCR error field. The Fiasco binary ABI, kernel-bound
per-thread UTCBs, typed items, absolute timeouts, separate call-phase deadlines and
L4Re Runtime services remain pending.

`tests/userspace/l4sys.c` is built separately with each target C compiler. The
four-architecture QEMU matrix exercises C client/server exchanges and checks
rejection of out-of-range labels, typed items, unsupported timeouts and insufficient
rights. The AMD64 [Fiasco reference probe](../tests/reference/fiasco/README.md) checks
equivalent single-word, multiword and empty calls, send-only IPC and receive timeout.
