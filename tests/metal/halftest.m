// halftest: Metal `half` arithmetic on the NVIDIA device (fp16 lowering check).
//   clang -fobjc-arc -O2 -o halftest halftest.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void hmath(device const half *a [[buffer(0)]], device const half4 *b [[buffer(1)]],\n"
     "                  device half *o [[buffer(2)]], device float *of [[buffer(3)]],\n"
     "                  uint i [[thread_position_in_grid]]) {\n"
     "    half x = a[i];\n"
     "    half4 v = b[i];\n"
     "    half y = fma(x, v.x, v.y) + sqrt(abs(v.z)) - mix(v.w, x, half(0.25h));\n"
     "    o[i] = y;\n"
     "    of[i] = float(y) * 2.0f;\n"
     "}\n";

static float h2f(uint16_t h)
{
    __fp16 v;
    memcpy(&v, &h, 2);
    return (float)v;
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
        if (!lib) { printf("RESULT FAIL: library: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> ps =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"hmath"] error:&err];
        if (!ps) { printf("RESULT FAIL: pipeline: %s\n", err.localizedDescription.UTF8String); return 1; }

        const NSUInteger n = 4096;
        id<MTLBuffer> a = [dev newBufferWithLength:n * 2 options:MTLResourceStorageModeShared];
        id<MTLBuffer> b = [dev newBufferWithLength:n * 8 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o = [dev newBufferWithLength:n * 2 options:MTLResourceStorageModeShared];
        id<MTLBuffer> of = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
        __fp16 *pa = a.contents, *pb = b.contents;
        for (NSUInteger i = 0; i < n; i++) {
            pa[i] = (__fp16)((float)(i % 97) / 16.0f - 2.0f);
            for (int k = 0; k < 4; k++) pb[i * 4 + k] = (__fp16)((float)((i * 7 + k * 13) % 61) / 8.0f - 3.0f);
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        [ce setBuffer:a offset:0 atIndex:0];
        [ce setBuffer:b offset:0 atIndex:1];
        [ce setBuffer:o offset:0 atIndex:2];
        [ce setBuffer:of offset:0 atIndex:3];
        [ce dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) { printf("RESULT FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String); return 1; }

        int wrong = 0;
        uint16_t *ro = o.contents;
        float *rf = of.contents;
        for (NSUInteger i = 0; i < n; i++) {
            float x = pa[i], v0 = pb[i * 4], v1 = pb[i * 4 + 1], v2 = pb[i * 4 + 2], v3 = pb[i * 4 + 3];
            float ref = fmaf(x, v0, v1) + sqrtf(fabsf(v2)) - (v3 + (x - v3) * 0.25f);
            float got = h2f(ro[i]);
            float tol = 0.02f + fabsf(ref) * 4e-3f;
            // Fast math lets the float output keep more precision than half.
            if (fabsf(got - ref) > tol || fabsf(rf[i] - 2.0f * ref) > 2.0f * tol) {
                if (wrong < 5) printf("  [%lu] ref %f got %f (float out %f)\n", (unsigned long)i, ref, got, rf[i]);
                wrong++;
            }
        }
        printf("half: %lu elements, %d wrong\n", (unsigned long)n, wrong);
        printf("RESULT %s\n", wrong ? "FAIL" : "PASS");
        return wrong != 0;
    }
}
