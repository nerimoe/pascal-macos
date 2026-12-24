/* C ABI of rust/pascal-gpu-ffi (keep in sync with src/lib.rs). Call every
 * function except pgpu_version and pure pgpu_bindings_replace with the kext's lock held. */
#ifndef PASCAL_GPU_FFI_H
#define PASCAL_GPU_FFI_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

struct PgOps {
    void *ctx;
    uint32_t (*cfg_read32)(void *ctx, uint16_t off);
    void (*cfg_write32)(void *ctx, uint16_t off, uint32_t v);
    uint32_t (*bar0_read32)(void *ctx, uint32_t off);
    void (*bar0_write32)(void *ctx, uint32_t off, uint32_t v);
    uint64_t bar0_len;
    uint8_t *bar1;
    uint64_t bar1_len;
    void (*sleep_ms)(void *ctx, uint32_t ms);
    void (*delay_us)(void *ctx, uint32_t us);
    void (*log)(void *ctx, const uint8_t *msg, size_t len);
    void (*set_num)(void *ctx, const uint8_t *path, size_t plen, uint64_t v, uint8_t bits);
    void (*set_text)(void *ctx, const uint8_t *path, size_t plen, const uint8_t *v, size_t vlen);
    void (*set_flag)(void *ctx, const uint8_t *path, size_t plen, bool v);
    bool (*dma_alloc)(void *ctx, uint64_t size, uint8_t **cpu, uint64_t *bus);
    bool (*dma_free)(void *ctx, uint8_t *cpu, uint64_t bus, uint64_t size);
    bool (*window_copy)(void *ctx, uint32_t off, uint8_t *cpu, uint64_t len, bool write);
    uint8_t *(*mem_alloc)(void *ctx, uint64_t size);
    void (*mem_free)(void *ctx, uint8_t *cpu, uint64_t size);
};

enum {
    PG_SKIP_DEVINIT = 1 << 0,
    PG_FORCE_DEVINIT = 1 << 1,
    PG_SKIP_GR = 1 << 2,
    PG_KEEP_LINK = 1 << 3, /* leave the PCIe link at the VBIOS rate */
    PG_PMU = 1 << 4, /* private trace-matched MX250 signed PMU build */
    PG_POWER = 1 << 5, /* opt-in dynamic core policy; requires PG_PMU and 100 ms timer */
};

enum {
    PG_ERR = -3,
    PG_NO_DEVICE = -2,
    PG_BAD_ARGS = -1,
    PG_OK = 0,
    PG_NOT_GP108 = 1,
    PG_BAD_VBIOS = 2,
    PG_DEVINIT_FAILED = 3,
    PG_POST_CHECK_FAILED = 4,
    PG_BRINGUP_FAILED = 5,
};

struct PgInfo {
    uint32_t chipset, revision, gpc_count, tpc_count;
    uint64_t vram_size, bar1_size, va_start, va_end;
    uint32_t caps, pad; /* PG_CAP_* */
};
enum { PG_CAP_COMPRESSION = 1 };

struct PgExecEntry {
    uint64_t va;
    uint32_t dwords;
    uint32_t flags;
};

enum { PG_MAX_BINDINGS = 32768 };
struct PgBinding {
    uint64_t va, size;
    uint32_t handle, pad;
};
/* Distinct buffers; returns next count, PG_BAD_ARGS or PG_ERR (capacity). */
int32_t pgpu_bindings_replace(const struct PgBinding *old, size_t count,
                             struct PgBinding *next, size_t capacity,
                             uint64_t va, uint64_t size, uint32_t handle);

int32_t pgpu_init(const struct PgOps *ops, const uint8_t *vbios, size_t vbios_len, uint32_t flags);
int32_t pgpu_query_info(struct PgInfo *out);
int32_t pgpu_space_new(void);
int32_t pgpu_space_free(uint32_t space);
/* 1 idle, 0 busy/faulted channel, negative device error. */
int32_t pgpu_space_idle(uint32_t space);
int32_t pgpu_vram_alloc(uint64_t size, uint64_t align, uint64_t *addr);
void pgpu_vram_free(uint64_t addr, uint64_t size, uint64_t align);
/* Largest free run of whole 2 MiB pages; `total` is the sum of all such runs. */
uint64_t pgpu_vram_runs(uint64_t *total);
int32_t pgpu_bind_pages(uint32_t space, uint64_t va, const uint64_t *pages, size_t n, bool sys, uint8_t kind);
int32_t pgpu_bind_vram(uint32_t space, uint64_t va, uint64_t addr, uint64_t len, uint8_t kind);
int32_t pgpu_bind_done(uint32_t space);
int32_t pgpu_unbind(uint32_t space, uint64_t va, uint64_t len);
int32_t pgpu_chan_new(uint32_t space, bool copy_engine);
int32_t pgpu_chan_space(uint32_t chan);
int32_t pgpu_chan_free(uint32_t chan);
int32_t pgpu_exec(uint32_t chan, const struct PgExecEntry *e, size_t n, uint64_t *seq);
int32_t pgpu_completed(uint32_t chan, uint64_t *seq);
/* Services PFIFO interrupts; a channel that faulted is killed (see pgpu_chan_error). */
uint32_t pgpu_poll_errors(void);
/* Status only, under the GPU lock: does not read/ack PFIFO or re-arm MSI. */
bool pgpu_runtime_failed(void);
/* Routes PFIFO interrupts (fence non-stall interrupts, faults) to MSI. */
void pgpu_irq_enable(void);
void pgpu_power_tick(void);
/* Accumulated busy ns and GPU timer at the last power sample; call under the GPU lock. */
uint64_t pgpu_busy_ns(void);
uint64_t pgpu_busy_mark_ns(void);
/* Retained VRAM/MMU/firmware only; shell must freeze all clients and DMA. */
int32_t pgpu_suspend(void);
int32_t pgpu_resume_check(void);
int32_t pgpu_resume(void);
/* Administrator qualification only: retained VRAM/MMU, bus mastering enabled. */
int32_t pgpu_pmu_restart_probe(void);
/* Cold sleep: prepare with DMA on; check/devinit with DMA off; resume with DMA on. */
int32_t pgpu_cold_prepare(void);
int32_t pgpu_cold_resume_check(const uint8_t *vbios, size_t vbios_len, uint32_t flags);
int32_t pgpu_cold_resume(void);
/* After a failed cold resume and another power cycle: makes check/devinit/resume possible again. */
int32_t pgpu_cold_retry(void);
/* Administrator-only loss injection after cold prepare, with DMA disabled. */
int32_t pgpu_cold_loss_probe(void);
void pgpu_sleep_failed(void);
/* MSI service: handles PFIFO like pgpu_poll_errors, re-arms; returns PMC_INTR_0. */
uint32_t pgpu_irq(void);
/* Nonzero once the channel was killed by an MMU fault or PBDMA error. */
uint32_t pgpu_chan_error(uint32_t chan);
uint64_t pgpu_timestamp(void);
const uint8_t *pgpu_version(void);
/* Pure (no lock): length of the PCI ROM image chain at the start of vbios, 0 if none. */
size_t pgpu_vbios_chain_len(const uint8_t *vbios, size_t vbios_len);

/* implemented by the kext */
void pascal_rust_panic(const uint8_t *msg, size_t len) __attribute__((noreturn));

#ifdef __cplusplus
}
#endif

#endif
