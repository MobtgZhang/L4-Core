#ifndef L4_CORE_L4SYS_IPC_H
#define L4_CORE_L4SYS_IPC_H

#include <stdint.h>

typedef unsigned long l4_cap_idx_t;
typedef struct { long raw; } l4_msgtag_t;
typedef union { uint32_t raw; } l4_timeout_t;
typedef struct { unsigned long mr[1]; } l4_msg_regs_t;
typedef struct { l4_msg_regs_t message; unsigned long error; } l4_utcb_t;

#define L4_IPC_NEVER ((l4_timeout_t){0})

enum {
    L4_MSGTAG_ERROR = 0x8000,
    L4_IPC_ENOT_EXISTENT = 0x04,
    L4_IPC_SEABORTED = 0x0e
};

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

static inline unsigned l4_msgtag_has_error(l4_msgtag_t tag)
{
    return (unsigned)tag.raw & L4_MSGTAG_ERROR;
}

static inline l4_msg_regs_t *l4_utcb_mr_u(l4_utcb_t *utcb)
{
    return &utcb->message;
}

static inline unsigned long l4_ipc_error(l4_msgtag_t tag, l4_utcb_t *utcb)
{
    return l4_msgtag_has_error(tag) && utcb ? utcb->error : 0;
}

l4_msgtag_t l4_ipc_call(l4_cap_idx_t object, l4_utcb_t *utcb, l4_msgtag_t tag,
                      l4_timeout_t timeout);

#endif
