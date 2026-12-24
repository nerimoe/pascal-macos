// mtlprobe: Metal compute acceptance test for the MX250.
// Lists every MTLDevice, picks the NVIDIA one, compiles a Metal kernel from
// source at run time (Apple's compiler -> AIR -> NullMoth translator -> SPIR-V ->
// NVK/NAK sm61), dispatches it and checks every result on the CPU.
//
//   clang -fobjc-arc -O2 -o mtlprobe mtlprobe.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void fill(device uint *out [[buffer(0)]],\n"
     "                 constant uint &base [[buffer(1)]],\n"
     "                 uint gid [[thread_position_in_grid]]) {\n"
     "    out[gid] = gid * 3u + base;\n"
     "}\n"
     "kernel void saxpy(device float *y [[buffer(0)]], device const float *x [[buffer(1)]],\n"
     "                  constant float &a [[buffer(2)]], uint gid [[thread_position_in_grid]]) {\n"
     "    y[gid] = a * x[gid] + y[gid];\n"
     "}\n";

int main(int argc, const char **argv)
{
    @autoreleasepool {
        NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
        printf("Metal devices: %lu\n", (unsigned long)all.count);
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in all) {
            printf("  - %s registryID=%#llx lowPower=%d headless=%d removable=%d class=%s\n", d.name.UTF8String,
                   d.registryID, d.isLowPower, d.isHeadless, d.isRemovable, NSStringFromClass([d class]).UTF8String);
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound || [d.name rangeOfString:@"MX250"].location != NSNotFound)
                dev = d;
        }
        if (!dev) {
            printf("RESULT FAIL: no NVIDIA Metal device\n");
            return 1;
        }
        printf("using: %s (%s)\n", dev.name.UTF8String, NSStringFromClass([dev class]).UTF8String);

        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) {
            printf("RESULT FAIL: library: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        int failures = 0;

        // 1. integer fill
        {
            id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fill"] error:&err];
            if (!ps) {
                printf("RESULT FAIL: pipeline fill: %s\n", err.localizedDescription.UTF8String);
                return 1;
            }
            const NSUInteger n = 1 << 16;
            id<MTLBuffer> out = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
            memset(out.contents, 0xee, n * 4);
            uint32_t base = (uint32_t)arc4random() & 0xffff;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:ps];
            [enc setBuffer:out offset:0 atIndex:0];
            [enc setBytes:&base length:4 atIndex:1];
            [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [enc endEncoding];
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            [cb commit];
            [cb waitUntilCompleted];
            double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000;
            uint32_t *o = out.contents;
            NSUInteger bad = 0;
            for (NSUInteger i = 0; i < n; i++)
                bad += o[i] != (uint32_t)i * 3u + base;
            printf("fill: %lu threads, status %ld, %.2f ms, out[0]=%u out[%lu]=%u, %lu wrong\n", (unsigned long)n,
                   (long)cb.status, ms, o[0], (unsigned long)(n - 1), o[n - 1], (unsigned long)bad);
            failures += bad != 0 || cb.status != MTLCommandBufferStatusCompleted;
        }
        // 2. float saxpy
        {
            id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"saxpy"] error:&err];
            if (!ps) {
                printf("RESULT FAIL: pipeline saxpy: %s\n", err.localizedDescription.UTF8String);
                return 1;
            }
            const NSUInteger n = 1 << 20;
            id<MTLBuffer> y = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> x = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
            float *yp = y.contents, *xp = x.contents, a = 2.5f;
            for (NSUInteger i = 0; i < n; i++) {
                xp[i] = (float)i * 0.5f;
                yp[i] = (float)(i % 1000);
            }
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:ps];
            [enc setBuffer:y offset:0 atIndex:0];
            [enc setBuffer:x offset:0 atIndex:1];
            [enc setBytes:&a length:4 atIndex:2];
            [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [enc endEncoding];
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            [cb commit];
            [cb waitUntilCompleted];
            double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000;
            NSUInteger bad = 0;
            for (NSUInteger i = 0; i < n; i++) {
                float want = a * ((float)i * 0.5f) + (float)(i % 1000);
                if (fabsf(yp[i] - want) > 1e-3f * fmaxf(1.0f, fabsf(want)))
                    bad++;
            }
            printf("saxpy: %lu elements, status %ld, %.2f ms, y[12345]=%g, %lu wrong\n", (unsigned long)n, (long)cb.status,
                   ms, yp[12345], (unsigned long)bad);
            failures += bad != 0 || cb.status != MTLCommandBufferStatusCompleted;
        }
        printf("RESULT %s\n", failures ? "FAIL" : "PASS");
        return failures ? 1 : 0;
    }
}
