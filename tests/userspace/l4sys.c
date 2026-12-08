#include <l4/sys/ipc.h>
#include <stddef.h>

_Static_assert(offsetof(l4_utcb_t, message) == 0 && offsetof(l4_utcb_t, buffers) == 512
    && offsetof(l4_utcb_t, thread) == 984, "L4Re register-block offsets");

int l4sys_probe(l4_cap_idx_t endpoint, l4_cap_idx_t read_only)
{
    l4_utcb_t utcb = {0};
    l4_utcb_mr_u(&utcb)->mr[0] = 0x1234;
    l4_msgtag_t word = l4_msgtag(0, 1, 0, 0);
    l4_msgtag_t reply = l4_ipc_call(endpoint, &utcb, l4_msgtag(1L << 32, 1, 0, 0), L4_IPC_NEVER);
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

int l4sys_multiword_probe(l4_cap_idx_t endpoint)
{
    l4_utcb_t *utcb = l4_utcb();
    l4_msg_regs_t *registers = l4_utcb_mr();
    l4_buf_regs_t *buffers = l4_utcb_br();
    l4_thread_regs_t *control = l4_utcb_tcr();
    if (((uintptr_t)utcb & 1023) || registers->mr[62] || buffers->br[57] || control->user[2])
        return 3;
    registers->mr[62] = 0x12345678;
    buffers->bdr = 0x87654321;
    buffers->br[57] = 0xabc123;
    control->free_marker = 0x8a;
    control->user[2] = 0xcdef456;
    l4_msgtag_t unsupported = l4_ipc_call(endpoint, utcb, l4_msgtag(0, 9, 0, 0), L4_IPC_NEVER);
    if (l4_ipc_error(unsupported, utcb) != L4_IPC_SEABORTED)
        return 4;
    for (unsigned index = 0; index < 8; ++index)
        registers->mr[index] = 0x20 + index;
    l4_msgtag_t response = l4_ipc_call(endpoint, utcb, l4_msgtag(-9, 8, 0, 0), L4_IPC_NEVER);
    if (l4_ipc_error(response, utcb) || l4_msgtag_label(response) != 19 || l4_msgtag_words(response) != 2
            || registers->mr[0] != 0x27 || registers->mr[1] != 0x20 || registers->mr[2] != 0x22)
        return 1;
    response = l4_ipc_call(endpoint, utcb, l4_msgtag(7, 0, 0, 0), L4_IPC_NEVER);
    if (l4_ipc_error(response, utcb) || l4_msgtag_label(response) != -7 || l4_msgtag_words(response) != 0
            || registers->mr[0] != 0x27)
        return 2;
    if (registers->mr[62] != 0x12345678 || buffers->bdr != 0x87654321 || buffers->br[57] != 0xabc123
            || control->error || control->free_marker != 0x8a || control->user[2] != 0xcdef456)
        return 5;
    return 0;
}

int l4sys_server_probe(l4_cap_idx_t endpoint)
{
    l4core_ipc_listen(endpoint);
    l4_utcb_t *utcb = l4_utcb();
    unsigned long label = 1;
    l4_msgtag_t request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    l4_msg_regs_t *registers = l4_utcb_mr();
    if (l4_ipc_error(request, utcb) || label || l4_msgtag_label(request) != -9
            || l4_msgtag_words(request) != 8)
        return 1;
    for (unsigned index = 0; index < 8; ++index)
        if (registers->mr[index] != 0x20 + index)
            return 2;
    registers->mr[0] = 0x27;
    registers->mr[1] = 0x20;
    l4_msgtag_t response = l4_msgtag(19, 2, 0, 0);
    if (l4_ipc_error(l4_ipc_reply(L4_INVALID_CAP, utcb, response, L4_IPC_NEVER), utcb)
            || l4_ipc_error(l4_ipc_reply(L4_INVALID_CAP, utcb, response, L4_IPC_NEVER), utcb)
                != L4_IPC_ENOT_EXISTENT)
        return 3;
    request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    if (l4_ipc_error(request, utcb) || l4_msgtag_words(request) || l4_msgtag_label(request) != 7)
        return 4;
    response = l4_ipc_reply(L4_INVALID_CAP, utcb, l4_msgtag(-7, 0, 0, 0), L4_IPC_NEVER);
    return l4_ipc_error(response, utcb) != 0;
}

int l4sys_send_probe(l4_cap_idx_t endpoint, unsigned timed)
{
    l4_utcb_t *utcb = l4_utcb();
    l4_timeout_t timeout = l4_timeout(l4_timeout_rel(timed ? 625 : 0, timed ? 5 : 0),
                                     L4_IPC_TIMEOUT_NEVER);
    l4_msgtag_t response = l4_ipc_send(endpoint, utcb, l4_msgtag(0x5a, 0, 0, 0), timeout);
    return l4_ipc_error(response, utcb) != (timed ? L4_IPC_SETIMEOUT : 0);
}

int l4sys_receive_timeout_probe(void)
{
    l4_utcb_t *utcb = l4_utcb();
    unsigned long label = 25;
    l4_utcb_mr()->mr[0] = 0x71;
    l4_timeout_t timeout = l4_timeout(L4_IPC_TIMEOUT_NEVER, l4_timeout_rel(625, 5));
    l4_msgtag_t response = l4_ipc_wait(utcb, &label, timeout);
    return l4_ipc_error(response, utcb) != L4_IPC_RETIMEOUT || label != 25
        || l4_utcb_mr()->mr[0] != 0x71;
}
