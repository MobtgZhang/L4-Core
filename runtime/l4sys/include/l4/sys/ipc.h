#ifndef L4_CORE_L4SYS_IPC_H
#define L4_CORE_L4SYS_IPC_H

#include <stdint.h>
#include <l4/sys/utcb.h>

typedef unsigned long l4_cap_idx_t;
typedef struct { long raw; } l4_msgtag_t;
typedef struct { uint16_t t; } l4_timeout_s;
typedef union { uint32_t raw; } l4_timeout_t;

#define L4_IPC_NEVER ((l4_timeout_t){0})
#define L4_IPC_TIMEOUT_NEVER ((l4_timeout_s){0})
#define L4_INVALID_CAP (~0UL << 11)

enum {
    L4_MSGTAG_ERROR = 0x8000,
    L4_IPC_SETIMEOUT = 0x02,
    L4_IPC_RETIMEOUT = 0x03,
    L4_IPC_ENOT_EXISTENT = 0x04,
    L4_IPC_SEABORTED = 0x0e
};

static inline l4_timeout_s l4_timeout_rel(unsigned mantissa, unsigned exponent)
{
    return (l4_timeout_s){(uint16_t)((mantissa & 1023u) | ((exponent & 31u) << 10))};
}

static inline l4_timeout_t l4_timeout(l4_timeout_s send, l4_timeout_s receive)
{
    return (l4_timeout_t){((uint32_t)send.t << 16) | receive.t};
}

static inline l4_msgtag_t l4_msgtag(long label, unsigned words, unsigned items, unsigned flags)
{
    unsigned long raw = ((unsigned long)label << 16) | (words & 63u)
        | ((items & 63u) << 6) | (flags & 0xf000u);
    return (l4_msgtag_t){(long)raw};
}

static inline unsigned l4_msgtag_words(l4_msgtag_t tag)
{
    return (unsigned)tag.raw & 63u;
}

static inline long l4_msgtag_label(l4_msgtag_t tag)
{
    return tag.raw < 0 ? ~(~tag.raw >> 16) : tag.raw >> 16;
}

static inline unsigned l4_msgtag_has_error(l4_msgtag_t tag)
{
    return (unsigned)tag.raw & L4_MSGTAG_ERROR;
}

static inline unsigned long l4_ipc_error(l4_msgtag_t tag, l4_utcb_t *utcb)
{
    return l4_msgtag_has_error(tag) && utcb ? l4_utcb_tcr_u(utcb)->error : 0;
}

#ifdef __cplusplus
extern "C" {
#endif
l4_msgtag_t l4_ipc_call(l4_cap_idx_t object, l4_utcb_t *utcb, l4_msgtag_t tag,
                      l4_timeout_t timeout);
l4_msgtag_t l4_ipc_send(l4_cap_idx_t object, l4_utcb_t *utcb, l4_msgtag_t tag,
                      l4_timeout_t timeout);
l4_msgtag_t l4_ipc_wait(l4_utcb_t *utcb, unsigned long *label, l4_timeout_t timeout);
l4_msgtag_t l4_ipc_reply(l4_cap_idx_t reply_cap, l4_utcb_t *utcb, l4_msgtag_t tag,
                       l4_timeout_t timeout);
void l4core_ipc_listen(l4_cap_idx_t endpoint);
#ifdef __cplusplus
}
#endif

#endif
