// Runtime-bound private pointer arrays must retain addresses, offsets and nulls.
// clang -fobjc-arc -O2 runtime_ptrs.m -framework Metal -framework Foundation -o runtime_ptrs
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const source = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"kernel void pointers(device const float *a [[buffer(0)]],\n"
"                     device const float *b [[buffer(1)]],\n"
"                     device float *out [[buffer(2)]],\n"
"                     constant uint &n [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
"    device const float *p[4];\n"
"    for (uint j = 0; j < n; ++j)\n"
"        p[j] = j == 2 ? nullptr : (j & 1 ? b : a) + j * 64;\n"
"    float s = 0;\n"
"    for (uint j = 0; j < n; ++j) s += p[j] ? p[j][i] : -7.0f;\n"
"    out[i] = s;\n"
"}\n";

int main(void) {
    @autoreleasepool {
        id<MTLDevice> d = nil;
        for (id<MTLDevice> candidate in MTLCopyAllDevices())
            if ([candidate.name containsString:@"NVIDIA"]) d = candidate;
        if (!d) { puts("RESULT FAIL: no NVIDIA device"); return 1; }
        NSError *err = nil;
        id<MTLLibrary> lib = [d newLibraryWithSource:source options:nil error:&err];
        id<MTLComputePipelineState> ps = lib ? [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"pointers"] error:&err] : nil;
        if (!ps) { printf("RESULT FAIL: pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLCommandQueue> q = [d newCommandQueue];
        id<MTLBuffer> a = [d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
        id<MTLBuffer> b = [d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (!q || !a || !b || !out) { puts("RESULT FAIL: allocation"); return 1; }
        for (int i = 0; i < 256; ++i) { ((float *)a.contents)[i] = i + 1; ((float *)b.contents)[i] = 1000 + 2 * i; }
        int failures = 0;
        for (int alias = 0; alias < 2; ++alias) for (uint32_t n = 0; n <= 4; ++n) {
            memset(out.contents, 0xff, out.length);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setBuffer:a offset:0 atIndex:0];
            [ce setBuffer:alias ? a : b offset:0 atIndex:1];
            [ce setBuffer:out offset:0 atIndex:2];
            [ce setBytes:&n length:sizeof n atIndex:3];
            [ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            int wrong = 0;
            for (int i = 0; i < 64; ++i) {
                float want = 0;
                for (uint32_t j = 0; j < n; ++j)
                    want += j == 2 ? -7 : ((float *)(j & 1 && !alias ? b.contents : a.contents))[j * 64 + i];
                wrong += ((float *)out.contents)[i] != want;
            }
            printf("n=%u alias=%d wrong=%d/64 status=%lu%s\n", n, alias, wrong, (unsigned long)cb.status, cb.error ? " CB ERROR" : "");
            failures += wrong != 0 || cb.status != MTLCommandBufferStatusCompleted;
        }
        printf("RESULT %s: 10 cases, 640 values\n", failures ? "FAIL" : "PASS");
        return failures != 0;
    }
}
