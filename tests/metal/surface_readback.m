// Draws into IOSurface textures, or with an argument into presented drawables, and checks every pixel of the surface
// after each frame.
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"NVIDIA"]) d = x;
    const int W = 1283, H = 721; NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; vertex float4 v(uint i [[vertex_id]]) { return float4(float2((i<<1)&2, i&2)*2-1, 0, 1); } fragment float4 f(float4 p [[position]], constant uint &n [[buffer(0)]]) { uint2 q = uint2(p.xy); return float4((q.x + n) & 255, (q.y + 3*n) & 255, ((q.x >> 8) * 16 + (q.y >> 8)) & 255, 255) / 255; }" options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> ps = [d newRenderPipelineStateWithDescriptor:pd error:&e]; id<MTLCommandQueue> q = [d newCommandQueue];
    IOSurfaceRef s[3]; id<MTLTexture> t[3]; MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    for (int i = 0; i < 3; i++) { s[i] = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfacePixelFormat: @('BGRA'), (id)kIOSurfaceBytesPerRow: @(((W * 4) + 255) & ~255) }); t[i] = [d newTextureWithDescriptor:td iosurface:s[i] plane:0]; }
    CAMetalLayer *ml = nil; if (ac > 1) { ml = [CAMetalLayer layer]; ml.device = d; ml.pixelFormat = MTLPixelFormatBGRA8Unorm; ml.drawableSize = CGSizeMake(W, H); ml.framebufferOnly = NO; ml.maximumDrawableCount = 3; }
    long bad = 0, shown = 0, again = 0; id<MTLCommandBuffer> cb[3] = {}; const uint32_t N = 300; double t0 = CFAbsoluteTimeGetCurrent();
    for (uint32_t n = 0; n < N + 3; n++) { int i = n % 3;
        if (cb[i]) { [cb[i] waitUntilCompleted]; uint32_t k = n - 3; if (s[i] == s[(i + 1) % 3] || s[i] == s[(i + 2) % 3]) { again++; cb[i] = nil; goto draw; } /* drawn again since */ IOSurfaceLock(s[i], kIOSurfaceLockReadOnly, NULL); uint8_t *b = IOSurfaceGetBaseAddress(s[i]); size_t r = IOSurfaceGetBytesPerRow(s[i]);
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { uint8_t *p = b + y * r + x * 4; if (p[2] != ((x + k) & 255) || p[1] != ((y + 3 * k) & 255) || p[0] != ((((x >> 8) * 16 + (y >> 8))) & 255) || p[3] != 255) bad++; }
            IOSurfaceUnlock(s[i], kIOSurfaceLockReadOnly, NULL); cb[i] = nil; }
        draw: if (n >= N) continue;
        id<CAMetalDrawable> dr = [ml nextDrawable]; if (dr) { shown++; t[i] = dr.texture; s[i] = (IOSurfaceRef)CFRetain(dr.texture.iosurface); }
        cb[i] = [q commandBuffer]; MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = t[i]; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb[i] renderCommandEncoderWithDescriptor:rp]; [re setRenderPipelineState:ps]; [re setFragmentBytes:&n length:4 atIndex:0]; [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [re endEncoding]; if (dr) [cb[i] presentDrawable:dr]; [cb[i] commit]; }
    printf("%s: %ld wrong pixels in %u frames (%ld presented, %ld not checked), %.2f s\n", bad ? "FAIL" : "PASS", bad, N, shown, again, CFAbsoluteTimeGetCurrent() - t0); return bad != 0; } }
