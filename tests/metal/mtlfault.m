// mtlfault: GPU fault isolation. A kernel writes through a bogus device pointer (an MMU
// fault on an unmapped VA). The faulting command buffer must report an error
// instead of hanging forever, and a separate, well-behaved process started
// afterwards must still get correct results.
//   clang -fobjc-arc -O2 -o mtlfault mtlfault.m -framework Metal -framework Foundation
//   mtlfault fault     -> runs the faulting kernel, prints its command buffer status
//   mtlfault hang      -> runs a kernel that would take hours (4G iterations per thread)
//   mtlfault check     -> runs a correct kernel, RESULT PASS if results are right
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Ptr { device uint *p; };\n"
     "kernel void bad(constant Ptr &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    a.p[i * 1024u] = i;\n"
     "}\n"
     "kernel void spin(device uint *o [[buffer(0)]], constant uint &n [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
     "    uint acc = i;\n"
     "    for (uint k = 0; k < n; k++) acc = acc * 1664525u + 1013904223u;\n"
     "    o[i] = acc;\n"
     "}\n"
     "kernel void good(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    o[i] = i * 7u + 1u;\n"
     "}\n";

int main(int argc, const char **argv)
{
    @autoreleasepool {
        BOOL fault = argc > 1 && !strcmp(argv[1], "fault");
        BOOL hang = argc > 1 && !strcmp(argv[1], "hang");
        id<MTLDevice> dev = nil;
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound) dev = d;
        if (!dev) { printf("RESULT FAIL: no NVIDIA Metal device\n"); return 1; }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) { printf("RESULT FAIL: library: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> ps =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:fault ? @"bad" : hang ? @"spin" : @"good"] error:&err];
        if (!ps) { printf("RESULT FAIL: pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        const NSUInteger n = 4096;
        id<MTLBuffer> out = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
        uint64_t bogus = 0x7f0000000000ull;
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        if (fault)
            [ce setBytes:&bogus length:8 atIndex:0];
        else
            [ce setBuffer:out offset:0 atIndex:0];
        uint32_t forever = 0xffffffffu;
        if (hang) [ce setBytes:&forever length:4 atIndex:1];
        [ce dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];
        NSDate *t0 = [NSDate date];
        dispatch_semaphore_t s = dispatch_semaphore_create(0);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { dispatch_semaphore_signal(s); }];
        [cb commit];
        long timedout = dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC));
        double dt = -[t0 timeIntervalSinceNow];
        printf("command buffer: status %ld error %s after %.2f s%s\n", (long)cb.status,
               cb.error ? cb.error.localizedDescription.UTF8String : "none", dt, timedout ? " (TIMEOUT)" : "");
        if (fault || hang) {
            BOOL failed = !timedout && cb.status == MTLCommandBufferStatusError && cb.error != nil;
            printf("RESULT %s\n", failed ? "PASS" : "FAIL");
            return failed ? 0 : 1;
        }
        int wrong = 0;
        uint32_t *o = out.contents;
        for (NSUInteger i = 0; i < n; i++) wrong += o[i] != i * 7 + 1;
        BOOL passed = !timedout && cb.status == MTLCommandBufferStatusCompleted && cb.error == nil && !wrong;
        printf("good: %d/%lu wrong\nRESULT %s\n", wrong, (unsigned long)n, passed ? "PASS" : "FAIL");
        return passed ? 0 : 1;
    }
}
