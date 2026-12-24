/*
 * pgpu-test: exercises the PascalGPU kext from user space (macOS).
 * Opens the user client, allocates and binds system memory, creates a GR
 * channel, launches a compute shader (out[i] = base + i, 32 threads) and a
 * copy, waits on the kernel fence and checks the results.
 *
 *   cc -O2 -o pgpu-test pgpu_test.c -framework IOKit -I../../include
 */
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "pascal_gpu_uapi.h"

static io_connect_t conn;

static kern_return_t call(uint32_t sel, const void *in, size_t in_sz, void *out, size_t out_sz)
{
    size_t osz = out_sz;
    return IOConnectCallStructMethod(conn, sel, in, in_sz, out, out ? &osz : NULL);
}

struct buf {
    uint32_t handle;
    uint64_t va, size;
    uint32_t *cpu;
};

static int mem_sys(struct buf *b, uint64_t va, uint64_t size)
{
    struct pgpu_mem_new_in in = { .size = size, .align = 4096, .flags = PGPU_MEM_SYSMEM };
    struct pgpu_mem_new_out out;
    if (call(PGPU_SEL_MEM_NEW, &in, sizeof in, &out, sizeof out))
        return -1;
    mach_vm_address_t addr = 0;
    mach_vm_size_t len = 0;
    if (IOConnectMapMemory64(conn, out.handle, mach_task_self(), &addr, &len, kIOMapAnywhere))
        return -1;
    struct pgpu_vm_bind bind = { .handle = out.handle, .va = va, .size = out.size };
    if (call(PGPU_SEL_VM_BIND, &bind, sizeof bind, NULL, 0))
        return -1;
    *b = (struct buf){ out.handle, va, out.size, (uint32_t *)addr };
    return 0;
}

static const uint32_t shader_a[24] = {
    0xfde0070f, 0x001fbc01, 0x02170000, 0xf0c80000, 0x00070002, 0x4c980780, 0x00170003, 0x4c980780,
    0xfde007ef, 0x001fbc00, 0x00270002, 0x5c188100, 0x0ff70303, 0x5c100800, 0x00270004, 0x4c100000,
    0xfde000ef, 0x001fbc01, 0x00070204, 0xeedc2000, 0x0007000f, 0xe3000000, 0xff87000f, 0xe2400fff,
};

static void qmd_set(uint32_t *q, unsigned hi, unsigned lo, uint64_t v)
{
    for (unsigned b = lo; b <= hi; b++) {
        uint32_t bit = (v >> (b - lo)) & 1;
        q[b / 32] = (q[b / 32] & ~(1u << (b % 32))) | (bit << (b % 32));
    }
}

#define MTHD(subc, m, n) (0x20000000u | ((uint32_t)(n) << 16) | ((subc) << 13) | ((m) >> 2))
#define IMMD(subc, m, d) (0x80000000u | ((uint32_t)(d) << 16) | ((subc) << 13) | ((m) >> 2))
/* Cross 64-page binding batches and exercise both ends of a non-power-of-two allocation. */
static const uint64_t copy_bytes = 0x201000;

int main(void)
{
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(PGPU_SERVICE_CLASS));
    if (!svc || IOServiceOpen(svc, mach_task_self(), PGPU_UC_TYPE, &conn)) {
        fprintf(stderr, "cannot open %s user client\n", PGPU_SERVICE_CLASS);
        return 2;
    }
    struct pgpu_info info;
    if (call(PGPU_SEL_INFO, NULL, 0, &info, sizeof info)) {
        fprintf(stderr, "INFO failed\n");
        return 2;
    }
    printf("device: %s (%s) %04x:%04x chipset %#x rev %#x sm %u, %u GPC / %u TPC, VRAM %llu MiB, BAR1 %llu MiB, VA %#llx-%#llx\n",
           info.device_name, info.chip_name, info.vendor_id, info.device_id, info.chipset, info.revision, info.sm,
           info.gpc_count, info.tpc_count, info.vram_size >> 20, info.bar1_size >> 20, info.va_start, info.va_end);

    struct buf code, cb, qmd, out, pb, src, dst;
    if (mem_sys(&code, 0x1000000, 0x2000) || mem_sys(&cb, 0x2000000, 0x1000) || mem_sys(&qmd, 0x3000000, 0x1000) ||
        mem_sys(&out, 0x4000000, copy_bytes) || mem_sys(&pb, 0x5000000, 0x1000) || mem_sys(&dst, 0x7000000, copy_bytes)) {
        fprintf(stderr, "memory setup failed\n");
        return 1;
    }
    /* VRAM bounce buffer for the copy test (sys -> vram -> sys) */
    struct pgpu_mem_new_in vin = { .size = copy_bytes, .align = 0x10000, .flags = PGPU_MEM_VRAM };
    struct pgpu_mem_new_out vout;
    if (call(PGPU_SEL_MEM_NEW, &vin, sizeof vin, &vout, sizeof vout)) {
        fprintf(stderr, "VRAM alloc failed\n");
        return 1;
    }
    struct pgpu_vm_bind vb = { .handle = vout.handle, .va = 0x6000000, .size = vout.size };
    if (call(PGPU_SEL_VM_BIND, &vb, sizeof vb, NULL, 0)) {
        fprintf(stderr, "VRAM bind failed\n");
        return 1;
    }
    src = (struct buf){ vout.handle, 0x6000000, vout.size, NULL };

    memcpy(code.cpu, shader_a, sizeof shader_a);
    uint32_t base = 0xa5a50000u ^ (uint32_t)time(NULL) << 8;
    cb.cpu[0] = (uint32_t)out.va;
    cb.cpu[1] = (uint32_t)(out.va >> 32);
    cb.cpu[2] = base;
    memset(qmd.cpu, 0, 256);
    qmd_set(qmd.cpu, 134, 134, 1);
    qmd_set(qmd.cpu, 189, 189, 1);
    qmd_set(qmd.cpu, 190, 190, 1);
    qmd_set(qmd.cpu, 191, 191, 1);
    qmd_set(qmd.cpu, 366, 366, 1);
    qmd_set(qmd.cpu, 369, 368, 1);
    qmd_set(qmd.cpu, 378, 378, 1);
    qmd_set(qmd.cpu, 415, 384, 1);
    qmd_set(qmd.cpu, 431, 416, 1);
    qmd_set(qmd.cpu, 463, 448, 1);
    qmd_set(qmd.cpu, 579, 576, 1);
    qmd_set(qmd.cpu, 583, 580, 2);
    qmd_set(qmd.cpu, 607, 592, 32);
    qmd_set(qmd.cpu, 623, 608, 1);
    qmd_set(qmd.cpu, 639, 624, 1);
    qmd_set(qmd.cpu, 640, 640, 1);
    qmd_set(qmd.cpu, 991, 984, 8);
    qmd_set(qmd.cpu, 1055, 1024, cb.va & 0xffffffff);
    qmd_set(qmd.cpu, 1072, 1056, cb.va >> 32);
    qmd_set(qmd.cpu, 1087, 1075, 0x100 >> 4);
    for (uint64_t i = 0; i < copy_bytes / 4; i++) out.cpu[i] = (uint32_t)i * 2654435761u;
    memset(dst.cpu, 0xee, copy_bytes);

    uint32_t *p = pb.cpu, n = 0;
    p[n++] = MTHD(1, 0x0000, 1); p[n++] = 0xc1c0;
    p[n++] = MTHD(1, 0x1608, 2); p[n++] = (uint32_t)(code.va >> 32); p[n++] = (uint32_t)code.va;
    p[n++] = MTHD(1, 0x077c, 1); p[n++] = 0xff000000;
    p[n++] = MTHD(1, 0x0214, 1); p[n++] = 0xfe000000;
    p[n++] = IMMD(1, 0x1698, 0x1011);
    p[n++] = MTHD(1, 0x02b4, 1); p[n++] = (uint32_t)(qmd.va >> 8);
    p[n++] = IMMD(1, 0x02bc, 3);
    p[n++] = IMMD(1, 0x0110, 0);
    p[n++] = IMMD(1, 0x021c, 0x14);
    /* copy engine on the same GR channel: out (sys) -> VRAM -> dst (sys) */
    p[n++] = MTHD(4, 0x0000, 1); p[n++] = 0xc1b5;
    uint64_t steps[2][2] = { { out.va, src.va }, { src.va, dst.va } };
    for (int s = 0; s < 2; s++) {
        p[n++] = MTHD(4, 0x0400, 8);
        p[n++] = (uint32_t)(steps[s][0] >> 32); p[n++] = (uint32_t)steps[s][0];
        p[n++] = (uint32_t)(steps[s][1] >> 32); p[n++] = (uint32_t)steps[s][1];
        p[n++] = (uint32_t)copy_bytes; p[n++] = (uint32_t)copy_bytes; p[n++] = (uint32_t)copy_bytes; p[n++] = 1;
        p[n++] = IMMD(4, 0x0300, 0x186);
    }

    struct pgpu_chan_new_out ch;
    if (call(PGPU_SEL_CHAN_NEW, NULL, 0, &ch, sizeof ch)) {
        fprintf(stderr, "CHAN_NEW failed\n");
        return 1;
    }
    struct pgpu_time_out t0, t1;
    call(PGPU_SEL_TIME, NULL, 0, &t0, sizeof t0);
    struct pgpu_exec_in ex = { .chan = ch.chan, .count = 1 };
    ex.entries[0] = (struct pgpu_exec_entry){ pb.va, n, 0 };
    struct pgpu_exec_out eo;
    if (call(PGPU_SEL_EXEC, &ex, sizeof ex, &eo, sizeof eo)) {
        fprintf(stderr, "EXEC failed\n");
        return 1;
    }
    struct pgpu_wait_in wi = { .chan = ch.chan, .timeout_ms = 2000, .seq = eo.seq };
    struct pgpu_wait_out wo;
    if (call(PGPU_SEL_WAIT, &wi, sizeof wi, &wo, sizeof wo)) {
        fprintf(stderr, "WAIT failed\n");
        return 1;
    }
    call(PGPU_SEL_TIME, NULL, 0, &t1, sizeof t1);

    int bad = 0, badcopy = 0;
    for (int i = 0; i < 32; i++) {
        bad += out.cpu[i] != base + (uint32_t)i;
        badcopy += dst.cpu[i] != base + (uint32_t)i;
    }
    printf("channel %u: seq %llu, wait status %u (completed %llu), GPU time %llu us\n", ch.chan, eo.seq, wo.status,
           wo.completed, (t1.ns - t0.ns) / 1000);
    printf("compute: out[0]=%#x out[31]=%#x, %d/32 wrong; copy sys->vram->sys: dst[0]=%#x, %d/32 wrong\n",
           out.cpu[0], out.cpu[31], bad, dst.cpu[0], badcopy);
    unsigned dma_bad = 0;
    for (uint64_t i = 0; i < copy_bytes / 4; i++) {
        uint32_t expected = i < 32 ? base + (uint32_t)i : (uint32_t)i * 2654435761u;
        dma_bad += out.cpu[i] != expected || dst.cpu[i] != expected;
    }
    printf("DMA: %llu pages, %llu words, %u wrong\n", copy_bytes / 4096, copy_bytes / 4, dma_bad);
    struct pgpu_handle hc = { .handle = ch.chan };
    call(PGPU_SEL_CHAN_FREE, &hc, sizeof hc, NULL, 0);
    IOServiceClose(conn);
    int ok = wo.status == 0 && bad == 0 && badcopy == 0 && dma_bad == 0;
    printf("RESULT %s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
