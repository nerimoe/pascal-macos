// mtlflops: FMA throughput with 8 independent chains per thread (enough ILP to hide FMA latency), and a
// read-only bandwidth test with float4 loads, to estimate the clocks the GPU actually runs at.
//   clang -fobjc-arc -O2 -o mtlflops mtlflops.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdlib.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void fma8(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    float a0 = i * 1e-7f, a1 = a0 + 1, a2 = a0 + 2, a3 = a0 + 3, a4 = a0 + 4, a5 = a0 + 5, a6 = a0 + 6, a7 = a0 + 7;\n"
     "    const float m = 0.999f, c = 0.001f;\n"
     "    for (int k = 0; k < 512; k++) {\n"
     "        a0 = fma(a0, m, c); a1 = fma(a1, m, c); a2 = fma(a2, m, c); a3 = fma(a3, m, c);\n"
     "        a4 = fma(a4, m, c); a5 = fma(a5, m, c); a6 = fma(a6, m, c); a7 = fma(a7, m, c);\n"
     "    }\n"
     "    o[i] = a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7;\n"
     "}\n"
     "kernel void sum4(device const float4 *a [[buffer(0)]], device float *o [[buffer(1)]],\n"
     "                 uint i [[thread_position_in_grid]], uint n [[threads_per_grid]]) {\n"
     "    float4 s = 0; for (uint k = i; k < 16u * 1024u * 1024u; k += n) s += a[k];\n"
     "    o[i] = s.x + s.y + s.z + s.w;\n"
     "}\n";

static BOOL check_fma(id<MTLCommandQueue> q, id<MTLBuffer> o, NSUInteger nt)
{
    id<MTLBuffer> checked = [q.device newBufferWithLength:nt * 4 options:MTLResourceStorageModeShared];
    if (!checked) { fprintf(stderr, "RESULT FAIL: validation buffer allocation\n"); return NO; }
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:o sourceOffset:0 toBuffer:checked destinationOffset:0 size:nt * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) return NO;
    float *values = checked.contents;
    NSUInteger bad = 0;
    double decay = pow((double)0.999f, 512);
    for (NSUInteger i = 0; i < nt; i++) {
        double want = (8 * ((double)i * (double)1e-7f) + 28) * decay
            + 8 * (double)0.001f * (1 - decay) / (1 - (double)0.999f);
        bad += !isfinite(values[i]) || fabs(values[i] - want) > 1e-3 * fabs(want);
    }
    printf("FMA correctness: %lu values, %lu wrong\n", (unsigned long)nt, (unsigned long)bad);
    return bad == 0;
}

static double best_gpu_time(id<MTLCommandQueue> q, id<MTLComputePipelineState> ps, NSArray *bufs, NSUInteger threads, double seconds)
{
    double best = 1e9;
    double end = CFAbsoluteTimeGetCurrent() + seconds;
    double next_check = CFAbsoluteTimeGetCurrent() + 30;
    unsigned checks = 0;
    const NSUInteger batch = seconds > 0 ? 8 : 1;
    unsigned rounds = 0;
    for (; rounds < 4 || CFAbsoluteTimeGetCurrent() < end; rounds++) {
      @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        for (NSUInteger k = 0; k < [bufs count]; k++) [ce setBuffer:bufs[k] offset:0 atIndex:k];
        for (NSUInteger i = 0; i < batch; i++)
            [ce dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "RESULT FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String);
            exit(1);
        }
        double t = (cb.GPUEndTime - cb.GPUStartTime) / batch;
        if (t > 0 && t < best) best = t;
        // A final-only readback cannot observe earlier corruption during long loads.
        double now = CFAbsoluteTimeGetCurrent();
        if (seconds > 0 && now >= next_check) {
            if (!check_fma(q, bufs[0], threads)) exit(1);
            printf("periodic FMA check %u completed\n", ++checks);
            fflush(stdout);
            next_check = now + 30;
        }
      }
    }
    if (seconds > 0) printf("stress: %lu completed dispatches, %.0f seconds requested\n", (unsigned long)rounds * batch, seconds);
    return best;
}

int main(int argc, const char **argv)
{
    setvbuf(stdout, NULL, _IOLBF, 0);
    double seconds = 0;
    if (argc == 2) {
        char *end = NULL;
        seconds = strtod(argv[1], &end);
        if (*end || !isfinite(seconds) || seconds < 1 || seconds > 3600) return 2;
    } else if (argc != 1) return 2;
    @autoreleasepool {
        fprintf(stderr, "phase: enumerate Metal device\n");
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound) dev = d;
        if (!dev) { printf("no NVIDIA device\n"); return 1; }
        NSError *err = nil;
        fprintf(stderr, "phase: compile Metal library\n");
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        fprintf(stderr, "phase: create FMA pipeline\n");
        id<MTLComputePipelineState> f = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fma8"] error:&err];
        fprintf(stderr, "phase: create bandwidth pipeline\n");
        id<MTLComputePipelineState> s = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sum4"] error:&err];
        if (!f || !s) { printf("pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        const NSUInteger nt = 384 * 256;
        fprintf(stderr, "phase: allocate FMA output\n");
        id<MTLBuffer> o = [dev newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
        if (!q || !o) { fprintf(stderr, "RESULT FAIL: queue or FMA output allocation\n"); return 1; }
        fprintf(stderr, "phase: execute checked FMA load\n");
        double t = best_gpu_time(q, f, @[o], nt, seconds);
        double gflops = nt * 512.0 * 8 * 2 / t / 1e9;
        printf("FMA, 8 independent chains: %.1f GFLOP/s (%.2f ms) -> at 384 lanes x 2 flop/clk: >= %.0f MHz effective\n",
               gflops, t * 1e3, gflops * 1e3 / (384 * 2));
        if (!check_fma(q, o, nt)) return 1;
        fprintf(stderr, "phase: allocate 256 MiB bandwidth input\n");
        id<MTLBuffer> a = [dev newBufferWithLength:256u << 20 options:MTLResourceStorageModePrivate];
        id<MTLBuffer> o2 = [dev newBufferWithLength:65536 * 4 options:MTLResourceStorageModePrivate];
        if (!a || !o2) { fprintf(stderr, "RESULT FAIL: bandwidth allocation\n"); return 1; }
        fprintf(stderr, "phase: execute bandwidth load\n");
        t = best_gpu_time(q, s, @[a, o2], 65536, 0);
        printf("VRAM read (float4 loads): %.2f GB/s (%.2f ms)\n", (256u << 20) / t / 1e9, t * 1e3);
        printf("RESULT PASS\n");
    }
    return 0;
}
