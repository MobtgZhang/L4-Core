#include <l4/sys/ipc.h>
#include <pthread-l4.h>
#include <stdint.h>
#include <stdio.h>

static int server_failed;

static void *serve(void *argument)
{
    (void)argument;
    l4_utcb_t *utcb = l4_utcb();
    l4_umword_t label;
    l4_msgtag_t request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    server_failed = l4_ipc_error(request, utcb) || l4_msgtag_words(request) != 1
        || l4_utcb_mr_u(utcb)->mr[0] != 0x1234;
    l4_utcb_mr_u(utcb)->mr[0] = 0x5678;
    if (l4_ipc_error(l4_ipc_reply(L4_INVALID_CAP, utcb, l4_msgtag(0, 1, 0, 0), L4_IPC_NEVER), utcb))
        return (void *)1;

    request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    server_failed |= l4_ipc_error(request, utcb) || l4_msgtag_words(request) != 8
        || l4_msgtag_label(request) != -9;
    for (unsigned index = 0; index < 8; ++index)
        server_failed |= l4_utcb_mr_u(utcb)->mr[index] != 0x20 + index;
    l4_utcb_mr_u(utcb)->mr[0] = 0x27;
    l4_utcb_mr_u(utcb)->mr[1] = 0x20;
    if (l4_ipc_error(l4_ipc_reply(L4_INVALID_CAP, utcb, l4_msgtag(19, 2, 0, 0), L4_IPC_NEVER), utcb))
        return (void *)1;

    request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    server_failed |= l4_ipc_error(request, utcb) || l4_msgtag_words(request) != 0
        || l4_msgtag_label(request) != 7;
    if (l4_ipc_error(l4_ipc_reply(L4_INVALID_CAP, utcb, l4_msgtag(-7, 0, 0, 0), L4_IPC_NEVER), utcb))
        return (void *)1;

    request = l4_ipc_wait(utcb, &label, L4_IPC_NEVER);
    server_failed |= l4_ipc_error(request, utcb) || l4_msgtag_words(request) != 0
        || l4_msgtag_label(request) != 0x5a;
    return NULL;
}

int main(void)
{
    pthread_t server;
    l4_utcb_t *utcb = l4_utcb();
    l4_msg_regs_t *message = l4_utcb_mr_u(utcb);
    l4_buf_regs_t *buffers = l4_utcb_br_u(utcb);
    l4_thread_regs_t *control = l4_utcb_tcr_u(utcb);
    if ((uintptr_t)message - (uintptr_t)utcb != 0
            || (uintptr_t)buffers - (uintptr_t)utcb != 512
            || (uintptr_t)control - (uintptr_t)utcb != 984
            || sizeof(message->mr) != 63 * sizeof(l4_umword_t)
            || sizeof(buffers->br) != 58 * sizeof(l4_umword_t))
        goto failed;
    control->user[2] = 0xcdef456;
    l4_timeout_s finite = l4_timeout_from_us(200000);
    l4_timeout_t timeout = l4_timeout(finite, finite);
    if (pthread_create(&server, NULL, serve, NULL))
        goto failed;

    l4_utcb_mr_u(utcb)->mr[0] = 0x1234;
    l4_msgtag_t response = l4_ipc_call(pthread_l4_cap(server), utcb, l4_msgtag(0, 1, 0, 0), timeout);
    if (l4_ipc_error(response, utcb) || l4_msgtag_words(response) != 1 || l4_utcb_mr_u(utcb)->mr[0] != 0x5678)
        goto failed;
    puts("L4-DIFF ipc-word request=1234 reply=5678");

    for (unsigned index = 0; index < 8; ++index)
        l4_utcb_mr_u(utcb)->mr[index] = 0x20 + index;
    response = l4_ipc_call(pthread_l4_cap(server), utcb, l4_msgtag(-9, 8, 0, 0), timeout);
    if (l4_ipc_error(response, utcb) || l4_msgtag_words(response) != 2 || l4_msgtag_label(response) != 19
            || l4_utcb_mr_u(utcb)->mr[0] != 0x27 || l4_utcb_mr_u(utcb)->mr[1] != 0x20
            || l4_utcb_mr_u(utcb)->mr[2] != 0x22)
        goto failed;
    response = l4_ipc_call(pthread_l4_cap(server), utcb, l4_msgtag(7, 0, 0, 0), timeout);
    if (l4_ipc_error(response, utcb) || l4_msgtag_words(response) != 0 || l4_msgtag_label(response) != -7
            || l4_utcb_mr_u(utcb)->mr[0] != 0x27)
        goto failed;
    if (l4_ipc_error(l4_ipc_send(pthread_l4_cap(server), utcb, l4_msgtag(0x5a, 0, 0, 0), timeout), utcb))
        goto failed;

    void *status;
    if (pthread_join(server, &status) || status || server_failed)
        goto failed;
    puts("L4-DIFF ipc-multi request=-9:8 reply=19:2 empty=7:-7");
    if (control->user[2] != 0xcdef456)
        goto failed;
    puts("L4-DIFF utcb mr=0:63 br=512:58 tcr=984 user-preserved");
    puts("L4-DIFF ipc-send label=90 words=0");

    l4_umword_t label;
    response = l4_ipc_wait(utcb, &label, timeout);
    if (l4_ipc_error(response, utcb) != L4_IPC_RETIMEOUT)
        goto failed;
    puts("L4-DIFF receive-timeout");
    return 0;

failed:
    puts("L4-DIFF FAIL reference IPC probe");
    return 1;
}
