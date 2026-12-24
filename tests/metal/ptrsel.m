// ptrsel: pointers chosen at run time between a buffer argument and nullptr (llama.cpp's
// `p = src1 != src0 ? src1 + off : nullptr; ... p ? p[i] : x`), indexed afterwards.
//   clang -fobjc-arc -O2 -o ptrsel ptrsel.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void sel(device const float *a [[buffer(0)]], device const float *b [[buffer(1)]],\n"
     "                device float *o [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
     "    device const float *p = b != a ? b : nullptr;\n"
     "    o[i] = p ? p[i] : -1.0f;\n"
     "}\n"
     "kernel void selofs(device const char *a [[buffer(0)]], device const char *b [[buffer(1)]],\n"
     "                   device float *o [[buffer(2)]], constant uint &row [[buffer(3)]],\n"
     "                   uint i [[thread_position_in_grid]]) {\n"
     "    device const float *p = b != a ? (device const float *)(b + row * 64u * 4u) : nullptr;\n"
     "    o[i] = (p ? p[i % 64u] : 0.0f) + a[0] * 0.0f;\n"
     "}\n"
     "kernel void selhead(device const float *a [[buffer(0)]], device const float *b [[buffer(1)]],\n"
     "                    device float *o [[buffer(2)]], constant uint &row [[buffer(3)]],\n"
     "                    uint i [[thread_position_in_grid]]) {\n"
     "    device const float *p = b != a ? b : nullptr;\n"
     "    o[i] = p ? p[row] : -1.0f;\n"
     "}\n";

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
        id<MTLCommandQueue> q = [dev newCommandQueue];
        const NSUInteger n = 256;
        id<MTLBuffer> a = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> b = [dev newBufferWithLength:n * 4 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
        float *pa = a.contents, *pb = b.contents;
        for (NSUInteger i = 0; i < n; i++) pa[i] = 1000 + i;
        for (NSUInteger i = 0; i < n * 4; i++) pb[i] = i;
        int fails = 0;
        struct { const char *fn; BOOL same; uint32_t row; NSUInteger offset; } cases[] = {
            {"sel", NO, 0}, {"sel", YES, 0}, {"selofs", NO, 2}, {"selofs", YES, 2},
            {"selhead", NO, 0}, {"selhead", NO, 1}, {"selhead", NO, 7}, {"selhead", NO, 31},
            {"selhead", YES, 31}, {"selhead", YES, 0, 64}, {"selhead", YES, 7, 64}, {"selhead", YES, 31, 64},
        };
        for (size_t c = 0; c < sizeof cases / sizeof cases[0]; c++) {
            id<MTLComputePipelineState> ps =
                [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@(cases[c].fn)] error:&err];
            if (!ps) { printf("%s: pipeline: %s\n", cases[c].fn, err.localizedDescription.UTF8String); fails++; continue; }
            memset(o.contents, 0xff, n * 4);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setBuffer:a offset:0 atIndex:0];
            [ce setBuffer:cases[c].same ? a : b offset:cases[c].offset atIndex:1];
            [ce setBuffer:o offset:0 atIndex:2];
            [ce setBytes:&cases[c].row length:4 atIndex:3];
            [ce dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            int wrong = 0, first = -1;
            float *r = o.contents;
            for (NSUInteger i = 0; i < n; i++) {
                float want;
                if (!strcmp(cases[c].fn, "sel")) want = cases[c].same ? -1.0f : pb[i];
                else if (!strcmp(cases[c].fn, "selofs")) want = cases[c].same ? 0.0f : pb[cases[c].row * 64 + i % 64];
                else want = cases[c].same && !cases[c].offset ? -1.0f
                    : (cases[c].same ? pa : pb)[cases[c].offset / 4 + cases[c].row];
                if (r[i] != want) { wrong++; if (first < 0) first = (int)i; }
            }
            printf("%-7s same=%d row=%u offset=%lu: %d/%lu wrong", cases[c].fn, cases[c].same, cases[c].row,
                   (unsigned long)cases[c].offset, wrong, (unsigned long)n);
            if (first >= 0) printf(" (first [%d] got %g)", first, r[first]);
            printf("%s\n", cb.error ? " CB ERROR" : "");
            fails += wrong != 0 || cb.error;
        }
        printf("RESULT %s\n", fails ? "FAIL" : "PASS");
        return fails != 0;
    }
}
