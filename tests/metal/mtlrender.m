// mtlrender: offscreen Metal rendering test on the MX250.
// Draws a full-screen clear plus one triangle with per-vertex colours into a
// 64x64 RGBA8 texture, blits it to a shared buffer and checks pixels against a
// CPU reference (inside/outside the triangle, interpolated colour channel sums).
//
//   clang -fobjc-arc -O2 -o mtlrender mtlrender.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct V { float4 pos [[position]]; float4 col; };\n"
     "vertex V vs(uint vid [[vertex_id]], constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]]) {\n"
     "    V o; o.pos = p[vid]; o.col = c[vid]; return o;\n"
     "}\n"
     "fragment float4 fs(V in [[stage_in]]) { return in.col; }\n";

static int edge(float ax, float ay, float bx, float by, float px, float py)
{
    float e = (bx - ax) * (py - ay) - (by - ay) * (px - ax);
    return e > 0.5f ? 1 : (e < -0.5f ? -1 : 0);
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound)
                dev = d;
        if (!dev) {
            printf("RESULT FAIL: no NVIDIA Metal device\n");
            return 1;
        }
        printf("using: %s\n", dev.name.UTF8String);
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) {
            printf("RESULT FAIL: library: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!ps) {
            printf("RESULT FAIL: pipeline: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        const int W = 64, H = 64;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> rt = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> rb = [dev newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
        memset(rb.contents, 0x55, W * H * 4);

        // clip-space triangle; colours red, green, blue
        float pos[3][4] = { { -0.8f, -0.8f, 0, 1 }, { 0.8f, -0.8f, 0, 1 }, { 0.0f, 0.8f, 0, 1 } };
        float col[3][4] = { { 1, 0, 0, 1 }, { 0, 1, 0, 1 }, { 0, 0, 1, 1 } };

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = rt;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:ps];
        [re setVertexBytes:pos length:sizeof pos atIndex:0];
        [re setVertexBytes:col length:sizeof col atIndex:1];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(W, H, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:W * 4
      destinationBytesPerImage:W * H * 4];
        [be endEncoding];
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        [cb commit];
        [cb waitUntilCompleted];
        double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000;
        if (cb.status != MTLCommandBufferStatusCompleted)
            printf("command buffer status %ld error %s\n", (long)cb.status, cb.error.localizedDescription.UTF8String);

        // CPU reference: pixel centres in window coordinates (y down in Metal)
        float vx[3], vy[3];
        for (int i = 0; i < 3; i++) {
            vx[i] = (pos[i][0] * 0.5f + 0.5f) * W;
            vy[i] = (1.0f - (pos[i][1] * 0.5f + 0.5f)) * H;
        }
        const uint8_t *px = rb.contents;
        int inside = 0, outside = 0, bad = 0, unsure = 0;
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                float cx = x + 0.5f, cy = y + 0.5f;
                int e0 = edge(vx[0], vy[0], vx[1], vy[1], cx, cy);
                int e1 = edge(vx[1], vy[1], vx[2], vy[2], cx, cy);
                int e2 = edge(vx[2], vy[2], vx[0], vy[0], cx, cy);
                const uint8_t *p = px + (y * W + x) * 4;
                if (e0 == 0 || e1 == 0 || e2 == 0) {
                    unsure++;
                    continue;
                }
                int in = (e0 == e1 && e1 == e2);
                if (in) {
                    inside++;
                    int sum = p[0] + p[1] + p[2];
                    if (sum < 240 || sum > 270 || p[3] != 255)
                        bad++;
                } else {
                    outside++;
                    if (p[0] || p[1] || p[2] || p[3] != 255)
                        bad++;
                }
            }
        }
        const uint8_t *c = px + (40 * W + 32) * 4, *k = px;
        printf("render: %dx%d, status %ld, %.2f ms; centre pixel (32,40) rgba=%u,%u,%u,%u corner=%u,%u,%u,%u\n", W, H,
               (long)cb.status, ms, c[0], c[1], c[2], c[3], k[0], k[1], k[2], k[3]);
        printf("checked %d inside + %d outside pixels (%d on edges skipped): %d wrong\n", inside, outside, unsure, bad);
        // ASCII preview, every 4th pixel
        for (int y = 0; y < H; y += 4) {
            char line[W / 2 + 1];
            for (int x = 0; x < W; x += 2) {
                const uint8_t *p = px + (y * W + x) * 4;
                line[x / 2] = (p[0] | p[1] | p[2]) ? (p[0] > p[1] && p[0] > p[2] ? 'R' : p[1] > p[2] ? 'G' : 'B') : '.';
            }
            line[W / 2] = 0;
            printf("  %s\n", line);
        }
        int ok = cb.status == MTLCommandBufferStatusCompleted && bad == 0 && inside > 100;
        printf("RESULT %s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 1;
    }
}
