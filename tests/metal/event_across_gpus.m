// Shared events and IOSurfaces between the NVIDIA card and the other GPU, as Chrome uses them when a page's WebGPU or WebGL
// runs on one GPU and the page is drawn by the other. For each owner of the event and each direction: the writer clears a
// surface to a colour of the round and signals, the reader waits, copies the surface out and signals back, the writer waits
// for that. All rounds are committed without waiting on the CPU. BAD=1 leaves the reader's wait out and must fail.
// clang -fobjc-arc -O1 -framework Metal -framework IOSurface -framework Foundation -framework CoreGraphics event_across_gpus.m
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>
enum { W = 512, H = 512, ROUNDS = 60 };
static int bad;
static uint32_t colour(int i) { return 0xff000000u | (uint32_t)((i * 37 + 11) & 255) << 16 | (uint32_t)((i * 91 + 5) & 255) << 8 | (uint32_t)((i * 151 + 77) & 255); }
static int check(id<MTLDevice> w, id<MTLDevice> r, id<MTLDevice> owner, const char *what) {
    IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth:@(W), (id)kIOSurfaceHeight:@(H), (id)kIOSurfaceBytesPerElement:@4, (id)kIOSurfaceBytesPerRow:@(W * 4), (id)kIOSurfacePixelFormat:@(0x42475241u)});
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> tw = [w newTextureWithDescriptor:d iosurface:s plane:0], tr = [r newTextureWithDescriptor:d iosurface:s plane:0];
    id<MTLSharedEvent> e = [owner newSharedEvent]; id<MTLCommandQueue> qw = [w newCommandQueue], qr = [r newCommandQueue];
    // a CPU waiter and a listener from before the other device has touched the event
    __block BOOL cpu = NO; __block uint64_t told = 0; dispatch_semaphore_t done = dispatch_semaphore_create(0), heard = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ cpu = [e waitUntilSignaledValue:ROUNDS timeoutMS:5000]; dispatch_semaphore_signal(done); });
    MTLSharedEventListener *l = [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_queue_create("l", 0)];
    [e notifyListener:l atValue:ROUNDS + 1 block:^(id<MTLSharedEvent> x, uint64_t v) { told = v; dispatch_semaphore_signal(heard); }];
    usleep(20000);
    NSMutableArray<id<MTLBuffer>> *out = [NSMutableArray new]; id<MTLCommandBuffer> last = nil;
    for (int i = 0; i < ROUNDS; i++) { @autoreleasepool {
        id<MTLBuffer> b = [r newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared]; memset(b.contents, 0, b.length); [out addObject:b];
        id<MTLCommandBuffer> cr = [qr commandBuffer];
        if (!bad) [cr encodeWaitForEvent:e value:2 * i + 1];
        id<MTLBlitCommandEncoder> bl = [cr blitCommandEncoder];
        [bl copyFromTexture:tr sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
        [bl endEncoding]; [cr encodeSignalEvent:e value:2 * i + 2]; [cr commit]; last = cr;
        id<MTLCommandBuffer> cw = [qw commandBuffer]; if (i) [cw encodeWaitForEvent:e value:2 * i];
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor]; const uint32_t c = colour(i);
        p.colorAttachments[0].texture = tw; p.colorAttachments[0].loadAction = MTLLoadActionClear; p.colorAttachments[0].storeAction = MTLStoreActionStore;
        p.colorAttachments[0].clearColor = MTLClearColorMake((c >> 16 & 255) / 255.0, (c >> 8 & 255) / 255.0, (c & 255) / 255.0, 1);
        [[cw renderCommandEncoderWithDescriptor:p] endEncoding]; [cw encodeSignalEvent:e value:2 * i + 1]; [cw commit];
    } }
    const BOOL ended = [e waitUntilSignaledValue:2 * ROUNDS timeoutMS:5000];
    if (ended) [last waitUntilCompleted];
    int wrong = 0;
    if (ended) for (int i = 0; i < ROUNDS; i++) { const uint32_t *px = out[i].contents; for (int k = 0; k < W * H; k++) if (px[k] != colour(i)) { wrong++; break; } }
    dispatch_semaphore_wait(done, dispatch_time(0, 6e9)); dispatch_semaphore_wait(heard, dispatch_time(0, 1e9));
    const int ok = ended && !wrong && cpu && told >= ROUNDS + 1;
    printf("%-34s value %llu/%d, wrong rounds %d, CPU waiter %d, listener %llu: %s\n", what, e.signaledValue, 2 * ROUNDS, wrong, cpu, told, ok ? "ok" : "FAIL"); fflush(stdout);
    CFRelease(s); return !ok;
}
int main(void) { @autoreleasepool {
    bad = getenv("BAD") != NULL; id<MTLDevice> o = nil, n = nil; int f = 0;
    for (id<MTLDevice> d in MTLCopyAllDevices()) { if ([d.name containsString:@"NVIDIA"]) n = d; else o = d; }
    if (!o || !n) { puts("SKIP: needs the NVIDIA card and another GPU"); return 77; }
    f += check(n, o, n, "NVIDIA to other, NVIDIA's event"); f += check(o, n, n, "other to NVIDIA, NVIDIA's event");
    f += check(n, o, o, "NVIDIA to other, other's event"); f += check(o, n, o, "other to NVIDIA, other's event");
    puts(f ? "FAIL" : "PASS"); return f != 0; } }
