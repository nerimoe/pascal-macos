// surface_strips [seconds] [device name part]: a browser's way to show a window. Every frame draws five 2624x352 IOSurfaces
// without a drawable, one command buffer each, two frames in flight. Each surface is read when its command buffer completes:
// it must hold exactly that frame. Then pairs of command buffers draw one surface back to back: the second one must win.
// With DYLD_INSERT_LIBRARIES=mx250.dylib (tools/mx250run) nothing is ever shown, so every copy is left out until this test
// reads the surface. BLIND=1 leaves the copies out without announcing the reads, STALE=1 reads too early: both must FAIL.
// clang -fobjc-arc -O2 -framework Metal -framework Foundation -framework IOSurface -framework CoreGraphics surface_strips.m -o surface_strips
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#include <dlfcn.h>
enum { STRIPS = 5, BUFFERS = 3, W = 2624, H = 352 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct V{float4 p[[position]];};vertex V v(uint i[[vertex_id]]){V o;o.p=float4(float2((i<<1)&2,i&2)*2-1,0,1);return o;}\n"
"struct U{float4 c;uint loops;};fragment float4 f(V i[[stage_in]],constant U&u[[buffer(0)]]){float a=i.p.x*1e-3;for(uint n=0;n<u.loops;n++)a=fma(a,.999f,1e-4f);return float4(u.c.rgb,a>1e9?0:1);}";
typedef struct { float c[4]; unsigned loops, pad[3]; } U;
static void color(unsigned k, unsigned char c[3]) { k = k * 2654435761u; c[0] = k >> 24; c[1] = k >> 16; c[2] = k >> 8; }
static unsigned wrong(IOSurfaceRef s, unsigned k) {   // BGRA
    unsigned char c[3]; color(k, c); unsigned bad = 0; IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
    const unsigned char *b = IOSurfaceGetBaseAddress(s); const size_t row = IOSurfaceGetBytesPerRow(s);
    for (int y = 0; y < H; y += 13) for (int x = 0; x < W; x += 41) { const unsigned char *p = b + y * row + x * 4; bad += abs(p[2] - c[0]) > 1 || abs(p[1] - c[1]) > 1 || abs(p[0] - c[2]) > 1 || p[3] != 255; }
    const unsigned char *p = b + (H - 1) * row + (W - 1) * 4; bad += abs(p[2] - c[0]) > 1 || p[3] != 255;
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL); return bad;
}
int main(int ac, char **av) { @autoreleasepool {
    const double secs = ac > 1 ? atof(av[1]) : 5; id<MTLDevice> D = nil; NSString *want = @(ac > 2 ? av[2] : "MX250");
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:want]) D = d;
    if (!D) { printf("no device named %s\n", want.UTF8String); return 2; }
    NSError *e = nil; id<MTLLibrary> L = [D newLibraryWithSource:kSource options:nil error:&e]; if (!L) { NSLog(@"%@", e); return 2; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [L newFunctionWithName:@"v"]; pd.fragmentFunction = [L newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> P = [D newRenderPipelineStateWithDescriptor:pd error:&e]; if (!P) { NSLog(@"%@", e); return 2; }
    if (getenv("BLIND")) {   // on-demand surfaces without the hooks that announce a reader: the test has to notice
        int (*on)(void) = (int (*)(void))dlsym(dlopen(class_getImageName(object_getClass(D)), RTLD_LAZY | RTLD_NOLOAD), "NVMTLSurfacesOnDemand"); printf("BLIND: on demand %d\n", on ? on() : -1); }
    id<MTLCommandQueue> Q = [D newCommandQueue];
    static IOSurfaceRef S[BUFFERS][STRIPS]; static id<MTLTexture> T[BUFFERS][STRIPS];
    for (int b = 0; b < BUFFERS; b++) for (int s = 0; s < STRIPS; s++) {
        S[b][s] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @(0x42475241) });
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
#if TARGET_OS_OSX
        td.storageMode = D.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
#endif
        T[b][s] = [D newTextureWithDescriptor:td iosurface:S[b][s] plane:0]; if (!T[b][s]) { puts("no surface texture"); return 2; }
    }
    void (^draw)(id<MTLCommandBuffer>, id<MTLTexture>, unsigned, unsigned) = ^(id<MTLCommandBuffer> C, id<MTLTexture> t, unsigned k, unsigned loops) {
        MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor renderPassDescriptor]; r.colorAttachments[0].texture = t;
        r.colorAttachments[0].loadAction = MTLLoadActionClear; r.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> E = [C renderCommandEncoderWithDescriptor:r]; unsigned char c[3]; color(k, c);
        U u = { { c[0] / 255.f, c[1] / 255.f, c[2] / 255.f, 1 }, loops }; [E setRenderPipelineState:P]; [E setFragmentBytes:&u length:sizeof u atIndex:0];
        [E drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [E endEncoding]; };
    const BOOL stale = getenv("STALE") != NULL;   // STALE=1 leaves out a strip now and then: the test must fail
    __block _Atomic unsigned bad = 0, badFrames = 0, errors = 0; int fail = 0;
    for (int load = 0; load < 2; load++) {   // 0: copies decide the rate; 1: about 1 ms of drawing per strip on an MX250
        dispatch_semaphore_t flight = dispatch_semaphore_create(2); unsigned n = 0; bad = badFrames = 0; const double t0 = CFAbsoluteTimeGetCurrent(); double skip = 0; unsigned n0 = 0;
        for (double t; (t = CFAbsoluteTimeGetCurrent() - t0) < secs + 1; n++) { @autoreleasepool {
            if (!skip && t > 1) { skip = t; n0 = n; }   // the first second compiles
            dispatch_semaphore_wait(flight, DISPATCH_TIME_FOREVER); const int b = n % BUFFERS; const unsigned frame = n;
            for (int s = 0; s < STRIPS; s++) {
                id<MTLCommandBuffer> C = [Q commandBuffer]; const unsigned k = (unsigned)load << 30 | (frame * STRIPS + s); IOSurfaceRef f = S[b][s]; if (!stale || frame % 50 != 49 || s) draw(C, T[b][s], k, load ? 150 : 1);
                [C addCompletedHandler:^(id<MTLCommandBuffer> c) { if (c.error) errors++; const unsigned w = wrong(f, k); bad += w; badFrames += w != 0; if (s == STRIPS - 1) dispatch_semaphore_signal(flight); }];
                [C commit]; } } }
        for (int i = 0; i < 2; i++) dispatch_semaphore_wait(flight, DISPATCH_TIME_FOREVER);
        const double t = CFAbsoluteTimeGetCurrent() - t0 - skip; for (int i = 0; i < 2; i++) dispatch_semaphore_signal(flight);
        printf("%s: %.1f frames/s, %u frames, wrong strips %u (%u pixels)\n", load ? "drawing" : "copies ", (n - n0) / t, n, badFrames, bad); fail |= badFrames != 0;
    }
    bad = badFrames = 0; const unsigned pairs = 400;
    for (unsigned i = 0; i < pairs; i++) { @autoreleasepool {
        id<MTLCommandBuffer> A = [Q commandBuffer], B = [Q commandBuffer]; draw(A, T[0][0], i * 2 + 7, 40); draw(B, T[0][0], i * 2 + 8, 1); [A commit]; [B commit]; [B waitUntilCompleted];
        if (A.error || B.error) errors++; if (wrong(S[0][0], i * 2 + 8)) badFrames++; } }
    printf("pairs  : %u, wrong %u\nerrors : %u\n%s\n", pairs, badFrames, errors, fail || badFrames || errors ? "FAIL" : "PASS");
    return fail || badFrames || errors;
} }
