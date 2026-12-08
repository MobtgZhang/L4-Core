#ifndef L4_CORE_L4SYS_UTCB_H
#define L4_CORE_L4SYS_UTCB_H

#define L4_UTCB_GENERIC_DATA_SIZE 63
#define L4_UTCB_GENERIC_BUFFERS_SIZE 58
#define L4_UTCB_MSG_REGS_OFFSET 0
#define L4_UTCB_BUF_REGS_OFFSET 512
#define L4_UTCB_THREAD_REGS_OFFSET 984
#define L4_UTCB_OFFSET 1024

typedef union {
    unsigned long mr[L4_UTCB_GENERIC_DATA_SIZE];
    unsigned long long mr64[L4_UTCB_GENERIC_DATA_SIZE];
} l4_msg_regs_t;

typedef struct {
    unsigned long bdr;
    unsigned long br[L4_UTCB_GENERIC_BUFFERS_SIZE];
} l4_buf_regs_t;

typedef struct {
    unsigned long error;
    unsigned long free_marker;
    unsigned long user[3];
} l4_thread_regs_t;

typedef struct {
    l4_msg_regs_t message;
    unsigned long reserved;
    l4_buf_regs_t buffers;
    l4_thread_regs_t thread;
} l4_utcb_t;

#ifdef __cplusplus
static_assert(sizeof(unsigned long) == 8 && sizeof(l4_utcb_t) == L4_UTCB_OFFSET, "64-bit UTCB layout");
extern "C" {
#else
_Static_assert(sizeof(unsigned long) == 8 && sizeof(l4_utcb_t) == L4_UTCB_OFFSET, "64-bit UTCB layout");
#endif

l4_utcb_t *l4_utcb(void);

#ifdef __cplusplus
}
#endif

static inline l4_msg_regs_t *l4_utcb_mr_u(l4_utcb_t *utcb)
{
    return &utcb->message;
}

static inline l4_buf_regs_t *l4_utcb_br_u(l4_utcb_t *utcb)
{
    return &utcb->buffers;
}

static inline l4_thread_regs_t *l4_utcb_tcr_u(l4_utcb_t *utcb)
{
    return &utcb->thread;
}

static inline l4_msg_regs_t *l4_utcb_mr(void)
{
    return l4_utcb_mr_u(l4_utcb());
}

static inline l4_buf_regs_t *l4_utcb_br(void)
{
    return l4_utcb_br_u(l4_utcb());
}

static inline l4_thread_regs_t *l4_utcb_tcr(void)
{
    return l4_utcb_tcr_u(l4_utcb());
}

#endif
