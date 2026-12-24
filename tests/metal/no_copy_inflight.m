// Build and run in the SSH lab's isolated macOS guest.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <sys/mman.h>

static int checkCase(id<MTLDevice> device, BOOL managed) {
    size_t length = managed ? 1048576 : 65536, words = length / sizeof(uint32_t);
    void *pages = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (pages == MAP_FAILED) return 1;
    for (size_t i = 0; i < words; i++) ((uint32_t *)pages)[i] = (uint32_t)i * 1664525u + 101u;
    __block atomic_uint callbacks = 0, completions = 0;
    __block void *callbackBytes = NULL;
    __block NSUInteger callbackLength = 0;
    dispatch_semaphore_t released = dispatch_semaphore_create(0);
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    unsigned bad = 0, checked = 0, blocked = 0;
    @autoreleasepool {
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLSharedEvent> gate = [device newSharedEvent];
        id<MTLBuffer> output = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> command = nil;
        if (!queue || !gate || !output || !output.contents) bad++;
        @autoreleasepool {
            MTLResourceOptions options = managed ? MTLResourceStorageModeManaged : MTLResourceStorageModeShared;
            id<MTLBuffer> source = [device newBufferWithBytesNoCopy:pages length:length options:options
                deallocator:^(void *p, NSUInteger n) {
                    callbackBytes = p; callbackLength = n;
                    atomic_fetch_add(&callbacks, 1);
                    dispatch_semaphore_signal(released);
                }];
            if (!source || source.length != length || source.contents != pages) bad++;
            if (!bad) {
                if (managed) [source didModifyRange:NSMakeRange(0, length)];
                command = [queue commandBuffer];
                if (!command || !command.retainedReferences) bad++;
                else {
                    [command encodeWaitForEvent:gate value:1];
                    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                    if (!blit) bad++;
                    else {
                        [blit copyFromBuffer:source sourceOffset:0 toBuffer:output destinationOffset:0 size:length];
                        [blit endEncoding];
                        [command addCompletedHandler:^(id<MTLCommandBuffer> c) {
                            (void)c; atomic_fetch_add(&completions, 1);
                            dispatch_semaphore_signal(completed);
                        }];
                        [command commit];
                    }
                }
            }
            // Drop the caller's source and encoder references before releasing the event.
            source = nil;
        }
        if (!bad) {
            blocked = dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)) != 0;
            if (!blocked || atomic_load(&completions) || atomic_load(&callbacks)) bad++;
        }
        // Always release a successfully encoded wait, including on a failed assertion.
        gate.signaledValue = 1;
        if (command && command.status >= MTLCommandBufferStatusCommitted) {
            if (blocked && dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) bad++;
            if (command.status != MTLCommandBufferStatusCompleted || command.error || atomic_load(&completions) != 1) bad++;
            if (!bad) for (size_t i = 0; i < words; i++) {
                if (((uint32_t *)output.contents)[i] != ((uint32_t *)pages)[i]) { bad++; break; }
                checked++;
            }
        }
        command = nil;
        queue = nil;
    }
    if (dispatch_semaphore_wait(released, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) ||
        atomic_load(&callbacks) != 1 || callbackBytes != pages || callbackLength != length) bad++;
    printf("case=%s blocked=%u checked=%u callbacks=%u completions=%u pointer-correct=%d length=%lu bad=%u\n",
           managed ? "Managed" : "Shared", blocked, checked, atomic_load(&callbacks), atomic_load(&completions),
           callbackBytes == pages, (unsigned long)callbackLength, bad);
    fflush(stdout);
    // Callback addresses are checked, never used to free memory; keep pages on failure.
    if (!bad) munmap(pages, length);
    return bad != 0;
}

int main(void) { @autoreleasepool {
    id<MTLDevice> device = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([NSStringFromClass([d class]) isEqualToString:@"NVMTLDevice"]) device = d;
    if (!device) { puts("RESULT FAIL: no NVMTLDevice"); return 1; }
    printf("device=%s class=%s\n", device.name.UTF8String, NSStringFromClass([device class]).UTF8String);
    for (unsigned mode = 0; mode < 2; mode++) if (checkCase(device, mode != 0)) {
        puts("RESULT FAIL: no-copy inflight lifetime"); return 1;
    }
    puts("RESULT PASS: no-copy inflight lifetime, two event-gated Shared/Managed copies, 278528 values");
    return 0;
} }
