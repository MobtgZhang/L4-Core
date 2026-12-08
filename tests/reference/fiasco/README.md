# Fiasco reference runs

The AMD64 IPC probe runs under upstream bootstrap, Fiasco, sigma0 and Moe.
Native runs an equivalent test through the C L4Sys adapter. Both guests emit the
same ordered markers for a single-word exchange, signed labels with zero- to
eight-word messages, 64-bit UTCB register-block offsets and user-field
preservation, send-only IPC and finite receive timeout. The probe leaves timing accuracy,
capability transfer and kernel-bound UTCB lifecycle untested.

| Upstream component | Revision |
| --- | --- |
| Fiasco | `736edb6cab841464bfec083f91a2bc86631ae549` |
| L4Re Core | `4321dea8b9bd4e6fa253262503fb0e91f61d8941` |
| bootstrap | `ea706395fd90eb9dd2ac3a2d1099966fee985d34` |
| mk | `b2970b2451ccda575029e3904d449903a6f0e831` |
| drivers-frst | `149e24224bab4f69e69fa114533bb719ee02e073` |

Set `L4RE_SRC`, `L4RE_BUILD`, `FIASCO_SRC` and `FIASCO_BUILD` to absolute paths
for an AMD64 L4Re source and object tree and a matching Fiasco build. Use an SMP
Fiasco configuration with serial console and kernel unit tests. Copy the probe into
the real `pkg/` directory of the L4Re tree before regenerating the project config.

```sh
mkdir -p "$L4RE_SRC/pkg/l4-core-ipc-probe" build
cp tests/reference/fiasco/{Control,Makefile,ipc.c} "$L4RE_SRC/pkg/l4-core-ipc-probe/"
make -C "$L4RE_BUILD" -j8
timeout 45s make -C "$L4RE_BUILD" qemu E=l4-core-ipc-probe \
  MODULES_LIST="$PWD/tests/reference/fiasco/modules.list" \
  MODULE_SEARCH_PATH="$FIASCO_BUILD" \
  QEMU_OPTIONS='-serial stdio -display none -monitor none -no-reboot -M q35 -m 512 -smp 4' \
  >build/fiasco-ipc-probe.log 2>&1
make check ARCH=x86_64 CPUS=4
make test-l4-diff
```

The first reference guest can stay idle after the probe exits. The comparator
requires Moe startup, the reference markers in order and Native boot completion.
The `timeout` process status by itself is insufficient to establish a pass.

The upstream `MapUtil` kernel unit test separately checks the mapping oracle.
It boots on one vCPU and validates the tagged mapping snapshots against Fiasco's
own AMD64 fixture. The Native guest has a separate hardware migration test.

```sh
timeout 30s make -C "$L4RE_BUILD" qemu E=map-util \
  MODULES_LIST="$PWD/tests/reference/fiasco/modules.list" \
  MODULE_SEARCH_PATH="$FIASCO_BUILD/utest" \
  QEMU_OPTIONS='-serial stdio -display none -monitor none -no-reboot -M q35 -m 512 -smp 1' \
  >build/fiasco-map-util.log 2>&1
python3 tools/check_l4_diff.py build/fiasco-ipc-probe.log build/x86_64/qemu.log \
  --reference-map build/fiasco-map-util.log \
  "$FIASCO_SRC/src/test/utest/mapdb/expected_map_util"
```
