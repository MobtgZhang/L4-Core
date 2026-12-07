#include <l4/sys/ipc.h>

int l4sys_probe(l4_cap_idx_t endpoint, l4_cap_idx_t read_only)
{
    l4_utcb_t utcb = {0};
    l4_utcb_mr_u(&utcb)->mr[0] = 0x1234;
    l4_msgtag_t word = l4_msgtag(0, 1, 0, 0);
    l4_msgtag_t reply = l4_ipc_call(endpoint, &utcb, l4_msgtag(1, 1, 0, 0), L4_IPC_NEVER);
    if (l4_ipc_error(reply, &utcb) != L4_IPC_SEABORTED)
        return 1;
    reply = l4_ipc_call(endpoint, &utcb, l4_msgtag(0, 1, 1, 0), L4_IPC_NEVER);
    if (l4_ipc_error(reply, &utcb) != L4_IPC_SEABORTED)
        return 2;
    reply = l4_ipc_call(endpoint, &utcb, word, (l4_timeout_t){0x04000000});
    if (l4_ipc_error(reply, &utcb) != L4_IPC_SEABORTED)
        return 3;
    reply = l4_ipc_call(read_only, &utcb, word, L4_IPC_NEVER);
    if (l4_ipc_error(reply, &utcb) != L4_IPC_ENOT_EXISTENT || l4_utcb_mr_u(&utcb)->mr[0] != 0x1234)
        return 4;
    reply = l4_ipc_call(endpoint, &utcb, word, L4_IPC_NEVER);
    if (l4_msgtag_has_error(reply) || l4_msgtag_words(reply) != 1 || l4_utcb_mr_u(&utcb)->mr[0] != 0x5678)
        return 5;
    return 0;
}
