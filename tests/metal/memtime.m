// Times buffer allocation plus release, and random reads over growing VRAM ranges (TLB reach).
#import <Metal/Metal.h>
static double now(void) { return CFAbsoluteTimeGetCurrent() * 1e3; }
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
"kernel void walk(device const uint *b [[buffer(0)]], device uint *o [[buffer(1)]], constant uint &mask [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
"  uint x = i * 2654435761u, s = 0;\n"
"  for (uint k = 0; k < 64; k++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; s += b[x & mask]; }\n"
"  o[i & 1023] = s; }\n"
"kernel void sum(device const uint *b [[buffer(0)]], device atomic_uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
"  if (b[i]) atomic_fetch_add_explicit(o, 1, memory_order_relaxed); }\n"
"kernel void dirty(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] = 0xdeadbeef; }\n";
int main(void) { @autoreleasepool {
    id<MTLDevice> d = nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"MX250"]) d = x;
    if (!d) return 2;
    NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:src options:nil error:&e];
    if (!l) { NSLog(@"%@", e); return 2; }
    id<MTLComputePipelineState> (^P)(NSString *) = ^(NSString *n) { return [d newComputePipelineStateWithFunction:[l newFunctionWithName:n] error:nil]; };
    id<MTLComputePipelineState> walk = P(@"walk"), sum = P(@"sum"), dirty = P(@"dirty");
    id<MTLCommandQueue> q = [d newCommandQueue];
    id<MTLBuffer> out = [d newBufferWithLength:4096 options:0];
    double (^run)(id<MTLComputePipelineState>, id<MTLBuffer>, uint32_t, NSUInteger) = ^(id<MTLComputePipelineState> p, id<MTLBuffer> b, uint32_t mask, NSUInteger n) {
        id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [c computeCommandEncoder];
        [en setComputePipelineState:p]; [en setBuffer:b offset:0 atIndex:0]; if (p != dirty) { [en setBuffer:out offset:0 atIndex:1]; }
        if (p == walk) [en setBytes:&mask length:4 atIndex:2];
        [en dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [en endEncoding];
        [c commit]; [c waitUntilCompleted]; return (c.GPUEndTime - c.GPUStartTime) * 1e3; };
    uint32_t wrong = 0;
    for (int priv = 1; priv >= 0; priv--) for (NSUInteger kb = 64; kb <= 65536; kb *= 8) {
        double a = 0, f = 0; int n = 4;
        for (int i = 0; i < n; i++) {
            double t = now(), u;
            @autoreleasepool { id<MTLBuffer> b = [d newBufferWithLength:kb * 1024 + (i & 1) * 12288 options:priv ? MTLResourceStorageModePrivate : 0]; a += now() - t;
                *(uint32_t *)out.contents = 0; run(sum, b, 0, b.length / 4); wrong += *(uint32_t *)out.contents; run(dirty, b, 0, b.length / 4); b = nil; u = now(); }
            f += now() - u;
        }
        printf("%-7s %6lu KB: allocate %8.2f ms, release %8.2f ms\n", priv ? "private" : "shared", (unsigned long)kb, a / n, f / n);
    }
    id<MTLBuffer> big = [d newBufferWithLength:256 << 20 options:MTLResourceStorageModePrivate];
    for (uint32_t mb = 1; mb <= 256; mb *= 4) { double best = 1e9; for (int i = 0; i < 4; i++) best = MIN(best, run(walk, big, mb * 262144 - 1, 1 << 20));
        printf("random reads over %3u MB: %6.0f M/s\n", mb, (1 << 20) * 64.0 / best / 1e3); }
    printf("RESULT %s: %u words not zero after allocation\n", wrong ? "FAIL" : "PASS", wrong); return wrong != 0;
} }
