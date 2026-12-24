// mtldisp: fixed cost per compute dispatch and per command buffer on the NVIDIA Metal device.
//   clang -fobjc-arc -O2 -o mtldisp mtldisp.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void tiny(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] += 1u; }\n";

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound) dev = d;
        if (!dev) { printf("RESULT FAIL: no NVIDIA Metal device\n"); return 1; }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"tiny"] error:&err];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLBuffer> o = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        for (int pass = 0; pass < 2; pass++) {
            for (NSUInteger n = 1; n <= 1000; n *= 10) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:ps];
                [ce setBuffer:o offset:0 atIndex:0];
                for (NSUInteger k = 0; k < n; k++)
                    [ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [ce endEncoding];
                NSDate *t0 = [NSDate date];
                [cb commit];
                [cb waitUntilCompleted];
                double wall = -[t0 timeIntervalSinceNow];
                if (pass) printf("%4lu dispatches in 1 command buffer: %.2f ms wall, %.1f us/dispatch, GPU %.2f ms\n", (unsigned long)n, wall * 1e3,
                                 wall * 1e6 / n, (cb.GPUEndTime - cb.GPUStartTime) * 1e3);
            }
            NSDate *t0 = [NSDate date];
            for (int k = 0; k < 100; k++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:ps];
                [ce setBuffer:o offset:0 atIndex:0];
                [ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [ce endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            if (pass) printf("100 command buffers, commit+wait each: %.2f ms per command buffer\n", -[t0 timeIntervalSinceNow] * 10);
        }
        /* MTLDISP_LOOP=n: n more single-dispatch command buffers, encode and commit+wait timed apart
         * (long enough to profile with sample(1)) */
        const char *loop = getenv("MTLDISP_LOOP");
        if (loop && atoi(loop) > 0) {
            const int n = atoi(loop);
            double enc = 0, run = 0;
            for (int k = 0; k < n; k++) {
                NSDate *t0 = [NSDate date];
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:ps];
                [ce setBuffer:o offset:0 atIndex:0];
                [ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [ce endEncoding];
                NSDate *t1 = [NSDate date];
                [cb commit];
                [cb waitUntilCompleted];
                enc += [t1 timeIntervalSinceDate:t0];
                run -= [t1 timeIntervalSinceNow];
            }
            printf("%d command buffers: encode %.1f us, commit+wait %.1f us each\n", n, enc * 1e6 / n, run * 1e6 / n);
        }
        printf("RESULT PASS\n");
    }
    return 0;
}
