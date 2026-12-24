/* Concurrent WAIT vs channel-free/reuse, and IOKit-serialized client-close.
 * No GPU commands submitted.
 * clang -std=c11 -O2 -Wall -Wextra -Werror -pthread -Iinclude \
 *   tests/gpu/pgpu_wait_revoke.c -framework IOKit -o pgpu-wait-revoke
 * CPU-model tests separately force the exact between-poll interleaving.
 */
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "pascal_gpu_uapi.h"

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static double now(void)
{
    struct timespec t;
    REQUIRE(clock_gettime(CLOCK_MONOTONIC, &t) == 0);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static io_connect_t connect_gpu(void)
{
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(PGPU_SERVICE_CLASS));
    io_connect_t conn = IO_OBJECT_NULL;
    REQUIRE(service != IO_OBJECT_NULL);
    kern_return_t rc = IOServiceOpen(service, mach_task_self(), PGPU_UC_TYPE, &conn);
    IOObjectRelease(service);
    REQUIRE(rc == KERN_SUCCESS);
    return conn;
}

static uint32_t channel_new(io_connect_t conn)
{
    struct pgpu_chan_new_out out = {0};
    size_t size = sizeof out;
    REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_CHAN_NEW, NULL, 0, &out, &size) == KERN_SUCCESS);
    REQUIRE(size == sizeof out && out.chan > 0 && out.chan < PGPU_MAX_CHANNELS);
    return out.chan;
}

static void channel_free(io_connect_t conn, uint32_t chan)
{
    struct pgpu_handle in = {.handle = chan};
    REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_CHAN_FREE, &in, sizeof in, NULL, NULL) == KERN_SUCCESS);
}

struct waiter {
    io_connect_t conn;
    uint32_t chan;
    atomic_int entered, finished;
    kern_return_t rc;
    struct pgpu_wait_out out;
    double elapsed;
};

static void *wait_thread(void *arg)
{
    struct waiter *w = arg;
    struct pgpu_wait_in in = {.chan = w->chan, .timeout_ms = 3000, .seq = 1};
    size_t size = sizeof w->out;
    double start = now();
    atomic_store(&w->entered, 1);
    w->rc = IOConnectCallStructMethod(w->conn, PGPU_SEL_WAIT, &in, sizeof in, &w->out, &size);
    w->elapsed = now() - start;
    atomic_store(&w->finished, 1);
    return NULL;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    for (int mode = 0; mode < 3; mode++) {
        io_connect_t conn = connect_gpu();
        uint32_t chan = channel_new(conn);
        /* A fresh channel must have sequence zero; otherwise seq=1 is not a pending wait. */
        struct pgpu_wait_in poll = {.chan = chan, .timeout_ms = 0, .seq = 1};
        struct pgpu_wait_out polled = {0};
        size_t size = sizeof polled;
        REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_WAIT, &poll, sizeof poll, &polled, &size) == KERN_SUCCESS);
        REQUIRE(polled.status == 1 && polled.completed == 0);
        struct waiter w = {.conn = conn, .chan = chan};
        atomic_init(&w.entered, 0);
        atomic_init(&w.finished, 0);
        pthread_t thread;
        REQUIRE(pthread_create(&thread, NULL, wait_thread, &w) == 0);
        double deadline = now() + 2;
        while (!atomic_load(&w.entered) && now() < deadline)
            usleep(1000);
        REQUIRE(atomic_load(&w.entered));
        usleep(50000);
        REQUIRE(!atomic_load(&w.finished));
        uint32_t reused = 0;
        double revoke_start = now();
        if (mode == 2) {
            REQUIRE(IOServiceClose(conn) == KERN_SUCCESS);
        } else {
            channel_free(conn, chan);
            if (mode == 1) {
                reused = channel_new(conn);
                REQUIRE(reused == chan);
            }
        }
        deadline = now() + 1;
        while (!atomic_load(&w.finished) && now() < deadline)
            usleep(1000);
        REQUIRE(atomic_load(&w.finished));
        REQUIRE(pthread_join(thread, NULL) == 0);
        double revoke_elapsed = now() - revoke_start;
        printf("mode=%s wait_rc=0x%x status=%u completed=%llu wait_ms=%.3f close_or_free_ms=%.3f\n",
               mode == 0 ? "free" : mode == 1 ? "reuse" : "close", w.rc, w.out.status,
               (unsigned long long)w.out.completed, w.elapsed * 1000, revoke_elapsed * 1000);
        if (mode == 2) {
            /* XNU takes the IPC write lock for close and a read lock for WAIT.
             * The in-flight WAIT drains before clientClose can revoke channels. */
            REQUIRE(w.rc == KERN_SUCCESS && w.out.status == 1 && w.out.completed == 0);
            REQUIRE(w.elapsed >= 2.9 && w.elapsed < 6 && revoke_elapsed < 6);
            size = sizeof polled;
            REQUIRE(IOConnectCallStructMethod(conn, PGPU_SEL_WAIT, &poll, sizeof poll, &polled, &size) != KERN_SUCCESS);
            io_connect_t next = connect_gpu();
            reused = channel_new(next);
            REQUIRE(reused == chan); /* Close really released the old channel. */
            channel_free(next, reused);
            REQUIRE(IOServiceClose(next) == KERN_SUCCESS);
        } else {
            REQUIRE(revoke_elapsed < 1 && w.elapsed < 2);
            REQUIRE(w.rc == kIOReturnBadArgument);
        }
        printf("PASS mode=%s chan=%u reused=%u wait_rc=0x%x elapsed_ms=%.3f\n",
               mode == 0 ? "free" : mode == 1 ? "reuse" : "close", chan, reused, w.rc, w.elapsed * 1000);
        if (mode != 2) {
            if (reused)
                channel_free(conn, reused);
            REQUIRE(IOServiceClose(conn) == KERN_SUCCESS);
        }
    }
    puts("PASS 2 concurrent WAIT revocations and serialized close drain; no GPU commands submitted");
    return 0;
}
