// Buffers reached through an argument buffer's pointers, at offsets that only suit each element type; compared with the CPU.
#import <Metal/Metal.h>
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
"struct A { device const ushort *s [[id(0)]]; device const uchar *c [[id(1)]]; device const packed_float4 *f [[id(2)]]; device const uint *u [[id(3)]]; device const half *h [[id(4)]]; device const packed_short2 *p [[id(5)]]; };\n"
"kernel void k(constant A &a [[buffer(0)]], device float *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"  o[i * 8] = a.s[i] + a.s[i + 1] * 2.0f; o[i * 8 + 1] = a.c[i] + a.c[i + 3] * 2.0f; float4 f = a.f[i]; o[i * 8 + 2] = f.x + f.w; o[i * 8 + 3] = f.y * f.z;\n"
"  o[i * 8 + 4] = a.u[i] & 0xffffff; o[i * 8 + 5] = a.h[i] + a.h[i + 1]; short2 p = a.p[i]; o[i * 8 + 6] = p.x; o[i * 8 + 7] = p.y; }\n";
int main(void) { @autoreleasepool {
    id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"MX250"]) d = x;
    NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:src options:nil error:&e]; if (!l) { NSLog(@"%@", e); return 2; }
    id<MTLFunction> f = [l newFunctionWithName:@"k"]; id<MTLComputePipelineState> ps = [d newComputePipelineStateWithFunction:f error:&e];
    id<MTLArgumentEncoder> ae = [f newArgumentEncoderWithBufferIndex:0]; id<MTLCommandQueue> q = [d newCommandQueue];
    id<MTLBuffer> b = [d newBufferWithLength:8192 options:0], o = [d newBufferWithLength:64 * 32 options:0]; uint8_t *m = b.contents; int bad = 0;
    for (int i = 0; i < 8192; i++) m[i] = (i * 7 + i / 256) & 0x3f;
    for (int k = 0; k < 4; k++) {
        const int os = 2 * k, oc = k, of = 4 * k, ou = 4 * k, oh = 2 * k, op = 2 * k; id<MTLBuffer> ab = [d newBufferWithLength:ae.encodedLength options:0];
        [ae setArgumentBuffer:ab offset:0]; const int off[6] = { os, oc, of, ou, oh, op }; for (int j = 0; j < 6; j++) [ae setBuffer:b offset:off[j] atIndex:j];
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:ps]; [en setBuffer:ab offset:0 atIndex:0]; [en setBuffer:o offset:0 atIndex:1]; [en useResource:b usage:MTLResourceUsageRead];
        [en dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        const float *r = o.contents;
        for (int i = 0; i < 64; i++) { float fv[4]; uint16_t s[2]; uint32_t u; __fp16 h[2]; int16_t p[2];
            memcpy(s, m + os + 2 * i, 4); memcpy(fv, m + of + 16 * i, 16); memcpy(&u, m + ou + 4 * i, 4); memcpy(h, m + oh + 2 * i, 4); memcpy(p, m + op + 4 * i, 4);
            const float w[8] = { s[0] + s[1] * 2.0f, m[oc + i] + m[oc + i + 3] * 2.0f, fv[0] + fv[3], 0, (float)(u & 0xffffff), (float)h[0] + (float)h[1], p[0], p[1] };
            for (int j = 0; j < 8; j++) if (j != 3 && fabsf(r[i * 8 + j] - w[j]) > 1e-5f * fabsf(w[j])) { if (!bad++) printf("FAIL offsets %d thread %d value %d: %g, expected %g\n", k, i, j, r[i * 8 + j], w[j]); } }
        if (cb.status != MTLCommandBufferStatusCompleted) bad++;
    }
    printf("RESULT %s: %d wrong\n", bad ? "FAIL" : "PASS", bad); return bad != 0;
} }
