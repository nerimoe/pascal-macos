// layer_frames [seconds]: a browser's window, checked on the screen. Every frame draws six 2600x352 IOSurfaces on the MX250, one command
// buffer each, waits until they are scheduled, makes them the contents of six layers and commits. Meanwhile the window is
// captured again and again: all six strips of a capture must come from the same frame, and frames must not go backwards.
// Run with DYLD_INSERT_LIBRARIES=mx250.dylib and MX250_FENCE=1 (commit with a fence) or 0 (wait for the copies);
// MX250_FENCE=2 leaves the fence out and must FAIL.
// clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework Cocoa -framework Metal -framework QuartzCore -framework IOSurface layer_frames.m -o layer_frames
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <stdatomic.h>
enum { N = 6, B = 5, W = 2600, H = 352, HUES = 6 };
static const float C[HUES][3] = { { 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 1, 1, 0 }, { 0, 1, 1 }, { 1, 0, 1 } };
static int hue(const uint8_t *p) { const int r = p[2] > 127, g = p[1] > 127, b = p[0] > 127, k = r | g << 1 | b << 2; static const int m[8] = { -1, 0, 1, 3, 2, 5, 4, -1 }; return m[k]; }
int main(int ac, char **av) { @autoreleasepool { const double secs = ac > 1 ? atof(av[1]) : 5; id<MTLDevice> D = MTLCreateSystemDefaultDevice(); printf("%s\n", D.name.UTF8String);
    CGImageRef (*shot)(CGRect, uint32_t, uint32_t, uint32_t) = dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); NSError *e = nil;
    id<MTLLibrary> L = [D newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; vertex float4 v(uint i[[vertex_id]]){return float4(float2((i<<1)&2,i&2)*2-1,0,1);} fragment float4 f(float4 p[[position]],constant float4&c[[buffer(0)]]){float a=p.x*1e-3;for(int n=0;n<int(c.w);n++)a=fma(a,.999f,1e-4f);return float4(c.rgb,a>1e9?0:1);}" options:nil error:&e]; if (!L) { NSLog(@"%@", e); return 2; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [L newFunctionWithName:@"v"]; pd.fragmentFunction = [L newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm; id<MTLRenderPipelineState> P = [D newRenderPipelineStateWithDescriptor:pd error:&e]; id<MTLCommandQueue> Q = [D newCommandQueue];
    [NSApplication sharedApplication]; NSApp.activationPolicy = NSApplicationActivationPolicyAccessory; NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(40, 60, W / 4, N * H / 4) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO]; w.level = NSScreenSaverWindowLevel; w.contentView.wantsLayer = YES;
    static IOSurfaceRef S[N][B]; static id<MTLTexture> T[N][B]; CALayer *l[N]; int cur[N];
    for (int i = 0; i < N; i++) { l[i] = [CALayer layer]; l[i].frame = CGRectMake(0, i * H / 4, W / 4, H / 4); [w.contentView.layer addSublayer:l[i]]; cur[i] = -1; for (int b = 0; b < B; b++) { S[i][b] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @(0x42475241) });
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeManaged; T[i][b] = [D newTextureWithDescriptor:td iosurface:S[i][b] plane:0]; } }
    [w orderFrontRegardless]; const uint32_t wid = (uint32_t)w.windowNumber; static _Atomic int stop, shots, torn, blank, back; static _Atomic long frame; static _Atomic int warm;
    dispatch_group_t g = dispatch_group_create(); dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ int last = -1; while (!stop) @autoreleasepool { const long f0 = frame; CGImageRef i = shot(CGRectNull, 8, wid, 1); if (!i) continue; CFDataRef d = CGDataProviderCopyData(CGImageGetDataProvider(i)); const uint8_t *p = CFDataGetBytePtr(d); const size_t row = CGImageGetBytesPerRow(i), iw = CGImageGetWidth(i), ih = CGImageGetHeight(i); int k[N], same = 1, bl = 0;
        for (int n = 0; n < N; n++) { k[n] = hue(p + row * (size_t)((n + .5) * ih / N) + iw / 2 * 4); int q = hue(p + row * (size_t)((n + .9) * ih / N) + iw / 9 * 4); bl |= k[n] < 0; same &= k[n] == k[0] && q == k[0]; } CFRelease(d); CGImageRelease(i); if (!warm) continue; shots++; if (bl) blank++; else if (!same) torn++; else { if (last >= 0 && (k[0] - last + HUES) % HUES == HUES - 1 && frame - f0 < 3) back++; last = k[0]; } } });
    const double t0 = CACurrentMediaTime(); double blocked = 0, tw = 0; long fw = 0; NSRunLoop *rl = NSRunLoop.currentRunLoop;
    while (CACurrentMediaTime() - t0 < secs + .7) @autoreleasepool { const long f = frame; id<MTLCommandBuffer> cb[N]; int use[N];
        for (int i = 0; i < N; i++) { int b = -1; for (int tries = 0; b < 0 && tries < 400; tries++) { for (int j = 1; j <= B; j++) { int c = (cur[i] + j + B) % B; if (c != cur[i] && !IOSurfaceIsInUse(S[i][c])) { b = c; break; } } if (b < 0) usleep(500); } if (b < 0) { puts("no free surface"); return 2; } use[i] = b;
            cb[i] = [Q commandBuffer]; MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new]; rp.colorAttachments[0].texture = T[i][b]; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore; id<MTLRenderCommandEncoder> r = [cb[i] renderCommandEncoderWithDescriptor:rp]; float c[4] = { C[f % HUES][0], C[f % HUES][1], C[f % HUES][2], i == N - 1 ? 400 : 60 }; [r setRenderPipelineState:P]; [r setFragmentBytes:c length:16 atIndex:0]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; [cb[i] commit]; }
        const double a = CACurrentMediaTime(); for (int i = 0; i < N; i++) [cb[i] waitUntilScheduled]; [CATransaction begin]; [CATransaction setDisableActions:YES]; for (int i = 0; i < N; i++) { l[i].contents = (__bridge id)S[i][use[i]]; cur[i] = use[i]; } [CATransaction commit]; blocked += CACurrentMediaTime() - a; frame = f + 1;
        if (!warm && CACurrentMediaTime() - t0 > .7) { warm = 1; tw = CACurrentMediaTime(); fw = f; blocked = 0; } [rl runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.0005]]; }
    const double el = CACurrentMediaTime() - tw; stop = 1; dispatch_group_wait(g, DISPATCH_TIME_FOREVER); const long n = frame - fw; const int ok = shots > 20 && !torn && !blank && !back;
    printf("%.1f frames/s, main thread waits %.2f ms a frame\n%d captures: %d torn, %d blank, %d backwards\n%s\n", n / el, blocked / n * 1e3, shots, torn, blank, back, ok ? "PASS" : "FAIL"); return !ok; } }
