/* Async copy engine channel: copies, a semaphore that never comes, and a deliberate MMU fault.
 * clang -arch x86_64 -std=c11 -O2 -Wall -Wextra -Werror -Iinclude \
 *   tests/gpu/pgpu_copy_channel.c -framework IOKit -o pgpu-copy-channel
 * pgpu-copy-channel [copy|stuck|fault]
 */
#include <stdbool.h>
#define main pgpu_single_channel_main
#include "pgpu_test.c"
#undef main
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static uint32_t chan;
static struct buf pb;

static struct pgpu_wait_out run(uint32_t n, uint32_t timeout_ms)
{
    struct pgpu_exec_in ex = {.chan = chan, .count = 1};
    ex.entries[0] = (struct pgpu_exec_entry){pb.va, n, 0};
    struct pgpu_exec_out out = {0};
    REQUIRE(call(PGPU_SEL_EXEC, &ex, sizeof ex, &out, sizeof out) == KERN_SUCCESS);
    struct pgpu_wait_in wi = {.chan = chan, .timeout_ms = timeout_ms, .seq = out.seq};
    struct pgpu_wait_out wo = {0};
    REQUIRE(call(PGPU_SEL_WAIT, &wi, sizeof wi, &wo, sizeof wo) == KERN_SUCCESS);
    return wo;
}

static uint32_t copy(uint32_t *p, uint64_t src, uint64_t dst, uint32_t len)
{
    uint32_t n = 0;
    p[n++] = MTHD(4, 0x0000, 1); p[n++] = 0xc1b5;
    p[n++] = MTHD(4, 0x0400, 8);
    p[n++] = (uint32_t)(src >> 32); p[n++] = (uint32_t)src; p[n++] = (uint32_t)(dst >> 32); p[n++] = (uint32_t)dst;
    p[n++] = len; p[n++] = len; p[n++] = len; p[n++] = 1;
    p[n++] = IMMD(4, 0x0300, 0x186);
    return n;
}

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "copy";
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(PGPU_SERVICE_CLASS));
    REQUIRE(svc && IOServiceOpen(svc, mach_task_self(), PGPU_UC_TYPE, &conn) == KERN_SUCCESS);
    struct buf a, b;
    REQUIRE(mem_sys(&pb, 0x1000000, 4096) == 0 && mem_sys(&a, 0x1100000, 1 << 20) == 0 && mem_sys(&b, 0x1300000, 1 << 20) == 0);
    struct pgpu_chan_new_in in = {.flags = PGPU_CHAN_COPY};
    struct pgpu_chan_new_out ch = {0};
    REQUIRE(call(PGPU_SEL_CHAN_NEW, &in, sizeof in, &ch, sizeof ch) == KERN_SUCCESS);
    chan = ch.chan;
    for (unsigned r = 0; r < 200; r++) {
        for (unsigned i = 0; i < 1 << 18; i += 61) { a.cpu[i] = i * 0x9e3779b9u + r; b.cpu[i] = 0; }
        struct pgpu_wait_out w = run(copy(pb.cpu, a.va, b.va, 1 << 20), 2000);
        REQUIRE(w.status == 0);
        for (unsigned i = 0; i < 1 << 18; i += 61) REQUIRE(b.cpu[i] == i * 0x9e3779b9u + r);
    }
    puts("PASS 200 copies of 1 MiB");
    if (!strcmp(mode, "stuck")) { /* host semaphore acquire of a value nobody writes */
        uint32_t *p = pb.cpu, n = 0;
        p[n++] = MTHD(0, 0x0010, 4); p[n++] = (uint32_t)(a.va >> 32); p[n++] = (uint32_t)a.va; p[n++] = 0x77777777; p[n++] = 0x1001;
        struct pgpu_wait_out w = run(n, 1000);
        printf("%s stuck: wait status %u (1 = timeout)\n", w.status == 1 ? "PASS" : "FAIL", w.status);
    } else if (!strcmp(mode, "fault")) {
        struct pgpu_wait_out w = run(copy(pb.cpu, a.va, 0x7f000000, 4096), 5000);
        printf("%s fault: wait status %u (2 = channel error)\n", w.status == 2 ? "PASS" : "FAIL", w.status);
    }
    return 0; /* the kext frees everything, stuck or not */
}
