// mtlbw: memory bandwidth and ALU throughput of the NVIDIA Metal device.
// Copies a 256 MiB private (VRAM) buffer, reads a 256 MiB shared (system RAM) buffer, and runs an FMA loop;
// prints GB/s and GFLOP/s from GPU-side timings (command buffer GPUStartTime/GPUEndTime).
//   clang -fobjc-arc -O2 -o mtlbw mtlbw.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void copy4(device const float4 *a [[buffer(0)]], device float4 *b [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
     "    b[i] = a[i];\n"
     "}\n"
     "kernel void fma_loop(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    float x = float(i) * 1e-6f, y = 1.0001f;\n"
     "    for (int k = 0; k < 1024; k++) { x = fma(x, y, 0.5f); y = fma(y, x, -0.25f); }\n"
     "    o[i] = x + y;\n"
     "}\n";

static double run(id<MTLCommandQueue> q, id<MTLComputePipelineState> ps, NSArray<id<MTLBuffer>> *bufs, NSUInteger threads)
{
    double best = 1e9;
    for (int r = 0; r < 4; r++) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        for (NSUInteger k = 0; k < bufs.count; k++) [ce setBuffer:bufs[k] offset:0 atIndex:k];
        [ce dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];
        NSDate *t0 = [NSDate date];
        [cb commit];
        [cb waitUntilCompleted];
        double wall = -[t0 timeIntervalSinceNow];
        double gpu = cb.GPUEndTime > cb.GPUStartTime ? cb.GPUEndTime - cb.GPUStartTime : wall;
        if (gpu < best) best = gpu;
    }
    return best;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound) dev = d;
        if (!dev) { printf("RESULT FAIL: no NVIDIA Metal device\n"); return 1; }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        id<MTLComputePipelineState> copy = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"copy4"] error:&err];
        id<MTLComputePipelineState> fmal = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fma_loop"] error:&err];
        if (!copy || !fmal) { printf("RESULT FAIL: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        const NSUInteger bytes = 256u << 20, n4 = bytes / 16;
        id<MTLBuffer> pa = [dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
        id<MTLBuffer> pb = [dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
        id<MTLBuffer> sa = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        double t = run(q, copy, @[pa, pb], n4);
        printf("VRAM -> VRAM copy: %.2f GB/s (read+write, %.1f ms)\n", 2.0 * bytes / t / 1e9, t * 1e3);
        t = run(q, copy, @[sa, pb], n4);
        printf("system RAM -> VRAM copy: %.2f GB/s (%.1f ms)\n", 1.0 * bytes / t / 1e9, t * 1e3);
        const NSUInteger nt = 384 * 1024;
        id<MTLBuffer> o = [dev newBufferWithLength:nt * 4 options:MTLResourceStorageModePrivate];
        t = run(q, fmal, @[o], nt);
        printf("FMA loop: %.1f GFLOP/s (%.1f ms)\n", nt * 1024.0 * 2 * 2 / t / 1e9, t * 1e3);
        printf("RESULT PASS\n");
    }
    return 0;
}
