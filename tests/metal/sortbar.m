// A bitonic sort in device memory inside one threadgroup, with each threadgroup_barrier flag.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
static const char *src =
"#include <metal_stdlib>\nusing namespace metal;\nstruct K { int x, y; float score, rx, ry; };\n"
"static bool order(K a, K b) { if (a.score > b.score) return true; if (a.score < b.score) return false; return a.x > b.x || (a.x >= b.x && a.y > b.y); }\n"
"kernel void s(device const int &n [[buffer(0)]], device const K *in [[buffer(1)]], device K *out [[buffer(2)]],"
" uint t [[thread_position_in_threadgroup]], uint bs [[threads_per_threadgroup]], uint g [[threadgroup_position_in_grid]]) {\n"
" if (g) return; uint m = 1; while (m < (uint)n) m <<= 1;\n"
" for (int i = t; i < n; i += bs) out[i] = in[i];\n"
" for (int i = n + t; i < (int)m; i += bs) out[i].score = -INFINITY;\n"
" threadgroup_barrier(mem_flags::FLAG);\n"
" for (uint k = 2; k <= m; k <<= 1) for (uint j = k >> 1; j; j >>= 1) {\n"
"  for (uint i = t; i < m; i += bs) { uint l = i ^ j; if (l > i) { K a = out[i], b = out[l]; bool o = order(a, b);"
"   if (((i & k) == 0 && !o) || ((i & k) == k && o)) { out[i] = b; out[l] = a; } } }\n"
"  threadgroup_barrier(mem_flags::FLAG); } }\n";
typedef struct { int x, y; float s, rx, ry; } K;
int main(int argc, char **argv) { @autoreleasepool {
    int bad = 0;
    for (id<MTLDevice> d in MTLCopyAllDevices()) for (NSString *flag in @[ @"mem_threadgroup", @"mem_device" ]) {
        NSError *e = nil;
        id<MTLLibrary> lib = [d newLibraryWithSource:[@(src) stringByReplacingOccurrencesOfString:@"FLAG" withString:flag] options:nil error:&e];
        id<MTLComputePipelineState> p = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"s"] error:&e];
        if (!p) { puts(e.description.UTF8String); return 2; }
        id<MTLCommandQueue> q = [d newCommandQueue];
        int wrongRuns = 0, worst = 0, runs = 40;
        for (int r = 0; r < runs; r++) {
            int n = 1000 + r * 331; MTLResourceOptions o = MTLResourceStorageModeShared, pv = MTLResourceStorageModePrivate;
            id<MTLBuffer> nb = [d newBufferWithBytes:&n length:4 options:o], in = [d newBufferWithLength:n * sizeof(K) options:o];
            size_t bytes = 32768 * sizeof(K);
            id<MTLBuffer> out = [d newBufferWithLength:bytes options:pv], rb = [d newBufferWithLength:bytes options:o];
            K *k = in.contents; for (int i = 0; i < n; i++) k[i] = (K){ i, i * 7, (float)((i * 2654435761u + r) >> 8), 1, 2 };
            id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:p]; [en setBuffer:nb offset:0 atIndex:0]; [en setBuffer:in offset:0 atIndex:1]; [en setBuffer:out offset:0 atIndex:2];
            [en dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)]; [en endEncoding];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromBuffer:out sourceOffset:0 toBuffer:rb destinationOffset:0 size:bytes]; [b endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            K *v = rb.contents; int w = 0; for (int i = 0; i + 1 < n; i++) w += v[i].s < v[i + 1].s;
            wrongRuns += w != 0; if (w > worst) worst = w;
        }
        printf("%s %-34s %-16s %d of %d runs out of order, worst %d places\n", wrongRuns ? "FAIL" : "PASS", d.name.UTF8String, flag.UTF8String, wrongRuns, runs, worst);
        bad += wrongRuns != 0;
    }
    return bad != 0;
} }
