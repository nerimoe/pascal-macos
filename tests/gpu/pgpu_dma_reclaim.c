/* Check internal channel DMA accounting and reuse on an r17 candidate.
 * clang -arch x86_64 -std=c11 -O2 -Wall -Wextra -Werror -Iinclude \
 *   tests/gpu/pgpu_dma_reclaim.c -framework IOKit -framework CoreFoundation -o pgpu-dma-reclaim
 * Requires an otherwise idle VM. Default submits only host semaphore fences;
 * --no-submit checks allocation/cleanup without submitting GPU commands.
 */
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pascal_gpu_uapi.h"

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
enum { ROUNDS = 32, CHANNELS = 8, FENCES = 3 };
static const uint64_t CHANNEL_BYTES = 8192 + 4096 + 65536;
struct accounting { uint64_t bytes, buffers; };

static uint64_t number(CFDictionaryRef props, CFStringRef key)
{
    CFTypeRef value = CFDictionaryGetValue(props, key);
    REQUIRE(value && CFGetTypeID(value) == CFNumberGetTypeID());
    int64_t n = -1;
    REQUIRE(CFNumberGetValue((CFNumberRef)value, kCFNumberSInt64Type, &n) && n >= 0);
    return (uint64_t)n;
}

static struct accounting accounting(io_service_t service)
{
    CFMutableDictionaryRef props = NULL;
    REQUIRE(IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS);
    struct accounting a = {number(props, CFSTR("InternalDMABytes")), number(props, CFSTR("InternalDMABuffers"))};
    CFRelease(props);
    return a;
}

static void check(io_service_t service, struct accounting baseline, unsigned channels)
{
    struct accounting a = accounting(service);
    if (a.bytes != baseline.bytes + channels * CHANNEL_BYTES || a.buffers != baseline.buffers + channels * 3) {
        fprintf(stderr, "DMA count mismatch: live_channels=%u actual=%llu/%llu baseline=%llu/%llu\n",
                channels, (unsigned long long)a.bytes, (unsigned long long)a.buffers,
                (unsigned long long)baseline.bytes, (unsigned long long)baseline.buffers);
        exit(1);
    }
}

int main(int argc, char **argv)
{
    REQUIRE(argc == 1 || (argc == 2 && !strcmp(argv[1], "--no-submit")));
    bool submit = argc == 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(PGPU_SERVICE_CLASS));
    REQUIRE(service != IO_OBJECT_NULL);
    struct accounting baseline = accounting(service);
    printf("baseline bytes=%llu buffers=%llu submit_fences=%d\n",
           (unsigned long long)baseline.bytes, (unsigned long long)baseline.buffers, submit);
    for (unsigned round = 0; round < ROUNDS; ++round) {
        io_connect_t conn = IO_OBJECT_NULL;
        REQUIRE(IOServiceOpen(service, mach_task_self(), PGPU_UC_TYPE, &conn) == KERN_SUCCESS);
        check(service, baseline, 0);
        uint32_t channels[CHANNELS];
        for (unsigned i = 0; i < CHANNELS; ++i) {
            struct pgpu_chan_new_out ch = {0};
            size_t size = sizeof ch;
            REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_CHAN_NEW, NULL, 0, &ch, &size) == KERN_SUCCESS);
            REQUIRE(size == sizeof ch && ch.chan > 0 && ch.chan < PGPU_MAX_CHANNELS);
            channels[i] = ch.chan;
            for (unsigned j = 0; j < i; ++j) REQUIRE(channels[j] != ch.chan);
            check(service, baseline, i + 1);
            struct pgpu_wait_in poll = {.chan = ch.chan, .timeout_ms = 0, .seq = 1};
            struct pgpu_wait_out waited = {0};
            size = sizeof waited;
            REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_WAIT, &poll, sizeof poll, &waited, &size) == KERN_SUCCESS);
            REQUIRE(size == sizeof waited && waited.status == 1 && waited.completed == 0);
            if (submit) for (unsigned seq = 1; seq <= FENCES; ++seq) {
                struct pgpu_exec_in ex = {.chan = ch.chan, .count = 0};
                struct pgpu_exec_out out = {0};
                size = sizeof out;
                REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_EXEC, &ex, sizeof ex, &out, &size) == KERN_SUCCESS);
                REQUIRE(size == sizeof out && out.seq == seq);
                poll.timeout_ms = 2000;
                poll.seq = out.seq;
                size = sizeof waited;
                REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_WAIT, &poll, sizeof poll, &waited, &size) == KERN_SUCCESS);
                REQUIRE(size == sizeof waited && waited.status == 0 && waited.completed == out.seq);
            }
        }
        unsigned live = CHANNELS;
        for (unsigned i = 0; i < CHANNELS; i += 2) {
            struct pgpu_handle h = {.handle = channels[i]};
            REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_CHAN_FREE, &h, sizeof h, NULL, NULL) == KERN_SUCCESS);
            check(service, baseline, --live);
        }
        REQUIRE(IOServiceClose(conn) == KERN_SUCCESS);
        check(service, baseline, 0);
        printf("PASS round=%u channels=%u explicit_free=%u implicit_close=%u fence_completions=%u bytes_restored=%llu buffers_restored=%llu\n",
               round, CHANNELS, CHANNELS / 2, CHANNELS / 2, submit ? CHANNELS * FENCES : 0,
               (unsigned long long)baseline.bytes, (unsigned long long)baseline.buffers);
    }
    IOObjectRelease(service);
    printf("PASS %u channels reclaimed across %u client closes; %u fence completions; no GR compute submitted\n",
           ROUNDS * CHANNELS, ROUNDS, submit ? ROUNDS * CHANNELS * FENCES : 0);
    return 0;
}
