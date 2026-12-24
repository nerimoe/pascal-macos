/* Reuse the checked shader, QMD packing and memory helpers from pgpu_test.c.
 * Its renamed entry point is not called by this test.
 * clang -arch x86_64 -std=c11 -O2 -Wall -Wextra -Werror -Iinclude \
 *   tests/gpu/pgpu_multi_channel.c -framework IOKit -o pgpu-multi-channel
 * Requires an idle candidate VM. No deliberate GPU faults.
 */
#include <stdbool.h>
#define main pgpu_single_channel_main
#include "pgpu_test.c"
#undef main

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
enum { CHANNELS = 8, ROUNDS = 16 };
static const uint32_t shader_b[16] = {
    0xfde007ef,0x001fbc00,0x00070002,0x4c980780,0x00170003,0x4c980780,0x6787f004,0x01012345,
    0xfde000ef,0x001fbc01,0x00070204,0xeedc2000,0x0007000f,0xe3000000,0xff87000f,0xe2400fff,
};
struct state {
    struct buf code, cb, qmd, out, pb;
    uint32_t chan, base;
    uint64_t seq;
    uint32_t qmd_template[64];
    bool active, initialized, constant;
};

static void create(struct state *s)
{
    struct pgpu_chan_new_out ch = {0};
    REQUIRE(call(PGPU_SEL_CHAN_NEW, NULL, 0, &ch, sizeof ch) == KERN_SUCCESS);
    s->chan = ch.chan;
    s->seq = 0;
    s->active = true;
    s->initialized = false;
    struct pgpu_wait_in poll = {.chan = s->chan, .timeout_ms = 0, .seq = 1};
    struct pgpu_wait_out out = {0};
    REQUIRE(call(PGPU_SEL_WAIT, &poll, sizeof poll, &out, sizeof out) == KERN_SUCCESS);
    REQUIRE(out.status == 1 && out.completed == 0);
}

static void destroy(struct state *s)
{
    struct pgpu_handle h = {.handle = s->chan};
    REQUIRE(call(PGPU_SEL_CHAN_FREE, &h, sizeof h, NULL, 0) == KERN_SUCCESS);
    s->active = false;
}

static void setup(struct state *s, unsigned i)
{
    uint64_t va = 0x1000000 + (uint64_t)i * 0x1000000;
    REQUIRE(mem_sys(&s->code, va, 8192) == 0);
    REQUIRE(mem_sys(&s->cb, va+0x10000, 4096) == 0);
    REQUIRE(mem_sys(&s->qmd, va+0x20000, 4096) == 0);
    REQUIRE(mem_sys(&s->out, va+0x30000, 4096) == 0);
    REQUIRE(mem_sys(&s->pb, va+0x40000, 4096) == 0);
    s->constant = (i & 1) != 0;
    memcpy(s->code.cpu, s->constant ? shader_b : shader_a, s->constant ? sizeof shader_b : sizeof shader_a);
    uint32_t *q = s->qmd.cpu;
    qmd_set(q,134,134,1);qmd_set(q,189,189,1);qmd_set(q,190,190,1);qmd_set(q,191,191,1);
    qmd_set(q,366,366,1);qmd_set(q,369,368,1);qmd_set(q,378,378,1);
    qmd_set(q,415,384,1);qmd_set(q,431,416,1);qmd_set(q,463,448,1);
    qmd_set(q,579,576,1);qmd_set(q,583,580,2);
    qmd_set(q,607,592,s->constant ? 1 : 32);qmd_set(q,623,608,1);qmd_set(q,639,624,1);
    qmd_set(q,640,640,1);qmd_set(q,991,984,8);
    qmd_set(q,1055,1024,s->cb.va & 0xffffffff);qmd_set(q,1072,1056,s->cb.va >> 32);
    qmd_set(q,1087,1075,0x100 >> 4);
    memcpy(s->qmd_template, q, sizeof s->qmd_template);
    s->cb.cpu[0] = (uint32_t)s->out.va;
    s->cb.cpu[1] = (uint32_t)(s->out.va >> 32);
    create(s);
}

static void submit(struct state *s, unsigned i, unsigned round)
{
    memset(s->out.cpu, 0xcd, 4096);
    s->base = 0x60000000u + round * 0x10000 + i * 256;
    s->cb.cpu[2] = s->base;
    memcpy(s->qmd.cpu, s->qmd_template, sizeof s->qmd_template);
    uint32_t *p = s->pb.cpu, n = 0;
    if (!s->initialized) {
        p[n++] = MTHD(1,0x0000,1);p[n++] = 0xc1c0;
        p[n++] = MTHD(1,0x1608,2);p[n++] = (uint32_t)(s->code.va >> 32);p[n++] = (uint32_t)s->code.va;
        p[n++] = MTHD(1,0x077c,1);p[n++] = 0xff000000;
        p[n++] = MTHD(1,0x0214,1);p[n++] = 0xfe000000;
    }
    p[n++] = IMMD(1,0x1698,0x1011);
    /* Code base and object binding must survive other channels' dispatches.
     * The QMD pointer is explicitly sent for every launch, as in pgpu-test. */
    p[n++] = MTHD(1,0x02b4,1);p[n++] = (uint32_t)(s->qmd.va >> 8);
    p[n++] = IMMD(1,0x02bc,3);
    p[n++] = IMMD(1,0x0110,0);p[n++] = IMMD(1,0x021c,0x14);
    struct pgpu_exec_in ex = {.chan = s->chan, .count = 1};
    ex.entries[0] = (struct pgpu_exec_entry){s->pb.va,n,0};
    struct pgpu_exec_out out = {0};
    REQUIRE(call(PGPU_SEL_EXEC, &ex, sizeof ex, &out, sizeof out) == KERN_SUCCESS);
    REQUIRE(out.seq == ++s->seq);
    s->initialized = true;
}

static void check(struct state *s)
{
    struct pgpu_wait_in wi = {.chan = s->chan, .timeout_ms = 2000, .seq = s->seq};
    struct pgpu_wait_out wo = {0};
    REQUIRE(call(PGPU_SEL_WAIT, &wi, sizeof wi, &wo, sizeof wo) == KERN_SUCCESS);
    REQUIRE(wo.status == 0 && wo.completed == s->seq);
    for (unsigned j = 0; j < 1024; ++j) {
        uint32_t expected = s->constant ? (j == 0 ? 0x12345678 : 0xcdcdcdcd) : (j < 32 ? s->base+j : 0xcdcdcdcd);
        if (s->out.cpu[j] != expected) {
            fprintf(stderr,"FAIL chan=%u seq=%llu kind=%s word=%u got=%#x expected=%#x\n",s->chan,
                    (unsigned long long)s->seq,s->constant?"constant":"linear",j,s->out.cpu[j],expected);
            exit(1);
        }
    }
}

int main(void)
{
    setvbuf(stdout,NULL,_IONBF,0);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching(PGPU_SERVICE_CLASS));
    REQUIRE(svc && IOServiceOpen(svc,mach_task_self(),PGPU_UC_TYPE,&conn) == KERN_SUCCESS);
    IOObjectRelease(svc);
    struct state states[CHANNELS] = {0};
    for (unsigned i = 0; i < CHANNELS; ++i) setup(&states[i],i);
    unsigned dispatches = 0;
    for (unsigned round = 0; round < ROUNDS; ++round) {
        if (round == 8) {
            const unsigned removed[] = {7,5,2,0};
            uint32_t reused = states[0].chan;
            for (unsigned j = 0; j < 4; ++j) destroy(&states[removed[j]]);
            create(&states[0]);
            REQUIRE(states[0].chan == reused);
            puts("PASS last-created context freed; lowest slot reused while four other contexts remain live");
        }
        unsigned live = 0;
        for (unsigned k = 0; k < CHANNELS; ++k) {
            unsigned i = (round & 1) ? CHANNELS-1-k : k;
            if (states[i].active) {submit(&states[i],i,round);++live;++dispatches;}
        }
        for (unsigned i = 0; i < CHANNELS; ++i) if (states[i].active) check(&states[i]);
        printf("PASS round=%u live_channels=%u checked_words=%u persistent_code_base_after_first_launch=1\n",round,live,live*1024);
    }
    for (unsigned i = 0; i < CHANNELS; ++i) {
        if (states[i].active) destroy(&states[i]);
        struct buf *buffers[] = {&states[i].code,&states[i].cb,&states[i].qmd,&states[i].out,&states[i].pb};
        for (unsigned j = 0; j < 5; ++j)
            REQUIRE(IOConnectUnmapMemory64(conn,buffers[j]->handle,mach_task_self(),(mach_vm_address_t)buffers[j]->cpu) == KERN_SUCCESS);
    }
    REQUIRE(IOServiceClose(conn) == KERN_SUCCESS);
    printf("PASS %u dispatches / %u checked words in one address space, persistent A/B code bases, explicit free and channel reuse\n",dispatches,dispatches*1024);
    return 0;
}
