// Threadgroup float4 pointers stepped through a loop, also through a float view, compared with the first GPU (the iGPU).
#import <Metal/Metal.h>
static NSString *src = @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "kernel void tp2(device float *in [[buffer(0)]], device float *o [[buffer(1)]], constant uint &n [[buffer(2)]], uint i [[thread_position_in_grid]], uint l [[thread_index_in_threadgroup]]) {\n"
    "  threadgroup float4 s[256]; for (uint k = l; k < 256; k += 32) s[k] = float4(k, k + 0.25f, k + 0.5f, k + 0.75f);\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup); float acc = 0;\n"
    "  for (uint r = 0; r < n * 3; r++) { threadgroup const float4 *p = s + (l & 7) + r; float4 a = 0; for (uint k = 0; k < n * 16; k++) a += p[k * 9]; acc += a.x + a.w; threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
    "  o[i] = acc; }\n"
    "kernel void tp3(device float *in [[buffer(0)]], device float *o [[buffer(1)]], constant uint &n [[buffer(2)]], uint i [[thread_position_in_grid]], uint l [[thread_index_in_threadgroup]]) {\n"
    "  threadgroup float4 A[200]; threadgroup float4 s[256]; threadgroup float *f = (threadgroup float *)A; for (uint k = l; k < 800; k += 32) f[k] = k * 2; for (uint k = l; k < 256; k += 32) s[k] = float4(k, k + 0.25f, k + 0.5f, k + 0.75f);\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup); float acc = 0;\n"
    "  for (uint r = 0; r < n * 3; r++) { threadgroup const float4 *q = (threadgroup const float4 *)(f + (l & 7) * 8), *p = s + (l & 7) + r; float4 a = 0; for (uint k = 0; k < n * 16; k++, p += 9, q += 5) a += *p * *q; acc += a.x + a.w; threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
    "  o[i] = acc; }\n"
    "";
int main(void) { @autoreleasepool {
    NSMutableDictionary *ref = [NSMutableDictionary new]; int bad = 0;
    for (id<MTLDevice> d in MTLCopyAllDevices()) for (NSString *k in @[@"tp2", @"tp3"]) {
        NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:src options:nil error:&e]; if (!l) { NSLog(@"%@", e); return 2; }
        id<MTLComputePipelineState> ps = [d newComputePipelineStateWithFunction:[l newFunctionWithName:k] error:&e];
        id<MTLBuffer> in = [d newBufferWithLength:8192 options:0], o = [d newBufferWithLength:8192 options:0]; uint32_t n = 1;
        id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:ps]; [en setBuffer:in offset:0 atIndex:0]; [en setBuffer:o offset:0 atIndex:1]; [en setBytes:&n length:4 atIndex:2];
        [en dispatchThreadgroups:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        NSData *x = [NSData dataWithBytes:o.contents length:8192]; if (!ref[k]) ref[k] = x; else if (![ref[k] isEqual:x]) { bad++; printf("FAIL %s\n", k.UTF8String); }
    }
    printf("RESULT %s\n", bad ? "FAIL" : "PASS"); return bad != 0;
} }
