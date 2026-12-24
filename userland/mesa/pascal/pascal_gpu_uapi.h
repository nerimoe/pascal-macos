/*
 * PascalGPU user-space interface (IOKit user client of the "PascalGPU" service).
 * Shared by the kext, test tools and Mesa's nvkmd/pascal backend. MIT.
 *
 * Model (deliberately close to nouveau's VM_BIND/EXEC uAPI, minus DRM):
 *  - Each IOServiceOpen() connection owns one GPU address space. User space
 *    picks GPU VAs inside [va_start, va_end) from PGPU_SEL_INFO; the kernel
 *    keeps its own per-space objects above va_end.
 *  - Memory objects are VRAM (device-local, not CPU-mappable) or SYSMEM
 *    (coherent, CPU-mappable with IOConnectMapMemory64(conn, handle, ...)).
 *  - Channels are PASCAL_CHANNEL_GPFIFO_A channels on the GR runlist with a
 *    graphics context; user space binds its own subchannel objects
 *    (SET_OBJECT 0xc1c0/0xc197/0xc1b5/0xa140/0x902d) in its push buffers.
 *  - PGPU_SEL_EXEC queues push buffers and returns a 64-bit sequence number;
 *    the kernel appends a host semaphore release (with WFI) of that number.
 *    PGPU_SEL_WAIT blocks until a sequence number has completed.
 * All structs are passed with IOConnectCallStructMethod (input and output
 * structs), little-endian, naturally aligned.
 */
#ifndef PASCAL_GPU_UAPI_H
#define PASCAL_GPU_UAPI_H

#include <stdint.h>

#define PGPU_SERVICE_CLASS "PascalGPU"
/* PascalAccel opens the same client for type PGPU_UC_TYPE: app sandboxes allow IOAccelerator services only */
#define PGPU_ACCEL_SERVICE_CLASS "PascalAccel"
#define PGPU_UC_TYPE 0x50475055u /* 'PGPU' */
#define PGPU_UAPI_VERSION 1

enum pgpu_selector {
    PGPU_SEL_INFO = 0,      /* out: struct pgpu_info */
    PGPU_SEL_MEM_NEW = 1,   /* in: pgpu_mem_new_in, out: pgpu_mem_new_out */
    PGPU_SEL_MEM_FREE = 2,  /* in: pgpu_handle */
    PGPU_SEL_VM_BIND = 3,   /* in: pgpu_vm_bind */
    PGPU_SEL_VM_UNBIND = 4, /* in: pgpu_vm_unbind */
    PGPU_SEL_CHAN_NEW = 5,  /* in: pgpu_chan_new_in or nothing, out: pgpu_chan_new_out */
    PGPU_SEL_CHAN_FREE = 6, /* in: pgpu_handle */
    PGPU_SEL_EXEC = 7,      /* in: pgpu_exec_in, out: pgpu_exec_out */
    PGPU_SEL_WAIT = 8,      /* in: pgpu_wait_in, out: pgpu_wait_out */
    PGPU_SEL_TIME = 9,      /* out: pgpu_time_out */
    PGPU_SEL_MEM_IMPORT = 10, /* in: pgpu_mem_import_in, out: pgpu_mem_new_out (0.9.4 and later) */
    PGPU_SEL_COUNT
};

/* Compressible kinds in pgpu_vm_bind take effect on 64 KiB and larger pages of VRAM. Bind and unbind such a range
 * as a whole: contents do not survive a change of part of it. New VRAM starts out uncompressed. */
#define PGPU_CAP_COMPRESSION 1u

struct pgpu_info {
    uint32_t uapi_version;
    uint32_t chipset;       /* 0x138 */
    uint32_t revision;      /* 0xa1 */
    uint32_t sm;            /* 61 */
    uint16_t vendor_id, device_id;
    uint16_t pci_domain;
    uint8_t pci_bus, pci_dev, pci_func, pci_revision;
    uint16_t caps;          /* PGPU_CAP_*, 0 before 0.9.8 */
    uint32_t gpc_count;
    uint32_t tpc_count;
    uint32_t cls_compute;   /* 0xc1c0 */
    uint32_t cls_eng3d;     /* 0xc197 */
    uint32_t cls_copy;      /* 0xc1b5 */
    uint32_t cls_m2mf;      /* 0xa140 */
    uint32_t cls_eng2d;     /* 0x902d */
    uint32_t cls_gpfifo;    /* 0xc06f */
    uint64_t vram_size;
    uint64_t bar1_size;
    uint64_t va_start;
    uint64_t va_end;
    char chip_name[16];     /* "GP108" */
    char device_name[48];   /* "NVIDIA GeForce MX250" */
};

enum pgpu_mem_flags {
    PGPU_MEM_VRAM = 1u << 0,
    PGPU_MEM_SYSMEM = 1u << 1,
};

struct pgpu_handle {
    uint32_t handle;
    uint32_t pad;
};

struct pgpu_mem_new_in {
    uint64_t size;          /* rounded up to 4 KiB (VRAM: 64 KiB if align says so) */
    uint64_t align;         /* power of two, >= 4096 */
    uint32_t flags;         /* exactly one of PGPU_MEM_VRAM / PGPU_MEM_SYSMEM */
    uint32_t pad;
};

struct pgpu_mem_new_out {
    uint32_t handle;        /* also the IOConnectMapMemory64 memory type (SYSMEM only) */
    uint32_t pad;
    uint64_t size;
};

/* The caller's own writable pages, wired until PGPU_SEL_MEM_FREE. Not mappable through the connection. */
struct pgpu_mem_import_in {
    uint64_t addr;          /* 4 KiB aligned */
    uint64_t size;          /* 4 KiB multiple */
};

struct pgpu_vm_bind {
    uint32_t handle;
    uint8_t pte_kind;       /* 0 = pitch; NVK's block-linear kinds otherwise */
    uint8_t pad[3];
    uint64_t mem_offset;    /* 4 KiB aligned */
    uint64_t va;            /* 4 KiB aligned, inside [va_start, va_end) */
    uint64_t size;          /* 4 KiB multiple */
};

struct pgpu_vm_unbind {
    uint64_t va;
    uint64_t size;
};

/* Channel ids are 1..PGPU_MAX_CHANNELS-1, shared by all processes. */
#define PGPU_MAX_CHANNELS 128

/* A channel of the async copy engine (class 0xc1b5 only), which runs beside GR (0.9.5 and later) */
#define PGPU_CHAN_COPY 1u

struct pgpu_chan_new_in {
    uint32_t flags;
    uint32_t pad;
};

struct pgpu_chan_new_out {
    uint32_t chan;
    uint32_t pad;
};

#define PGPU_EXEC_MAX 32

struct pgpu_exec_entry {
    uint64_t va;            /* push buffer GPU VA, 4-byte aligned */
    uint32_t dwords;        /* < 2^21 */
    uint32_t flags;         /* bit 0: no-prefetch */
};

struct pgpu_exec_in {
    uint32_t chan;
    uint32_t count;         /* 0 is allowed: returns a new fence after prior work */
    struct pgpu_exec_entry entries[PGPU_EXEC_MAX];
};

struct pgpu_exec_out {
    uint64_t seq;
};

struct pgpu_wait_in {
    uint32_t chan;
    uint32_t timeout_ms;    /* 0: poll */
    uint64_t seq;
};

struct pgpu_wait_out {
    uint64_t completed;     /* last completed sequence number on the channel */
    uint32_t status;        /* 0 done, 1 timeout, 2 channel error */
    uint32_t pad;
};

struct pgpu_time_out {
    uint64_t ns;
};

#endif
