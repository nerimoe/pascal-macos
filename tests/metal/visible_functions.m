#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>

static BOOL run(id<MTLDevice> d) {
    if (!d.supportsFunctionPointers) {
        printf("RESULT SKIP: supportsFunctionPointers=NO\n");
        return NO;
    }
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "[[visible]] uint add7(uint x) { return x + 7u; }\n"
        "[[visible]] uint mul3(uint x) { return x * 3u; }\n"
        "kernel void apply(device uint *out [[buffer(0)]], "
        "visible_function_table<uint(uint)> fs [[buffer(1)]], "
        "uint i [[thread_position_in_grid]]) { out[i] = fs[i & 1u](i); }\n";
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.languageVersion = MTLLanguageVersion3_0;
    NSError *err = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:src options:o error:&err];
    if (!lib) { printf("RESULT FAIL: library: %s\n", err.localizedDescription.UTF8String); return NO; }
    id<MTLFunction> a = [lib newFunctionWithName:@"add7"], b = [lib newFunctionWithName:@"mul3"];
    MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
    pd.computeFunction = [lib newFunctionWithName:@"apply"];
    if (!a || !b || !pd.computeFunction) { printf("RESULT FAIL: missing function\n"); return NO; }
    MTLLinkedFunctions *linked = [MTLLinkedFunctions new];
    linked.functions = @[a,b];
    pd.linkedFunctions = linked;
    id<MTLComputePipelineState> ps = [d newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&err];
    if (!ps) { printf("RESULT FAIL: pipeline: %s\n", err.localizedDescription.UTF8String); return NO; }
    MTLVisibleFunctionTableDescriptor *td = [MTLVisibleFunctionTableDescriptor visibleFunctionTableDescriptor];
    td.functionCount = 2;
    id<MTLVisibleFunctionTable> table = [ps newVisibleFunctionTableWithDescriptor:td];
    id<MTLFunctionHandle> ha = [ps functionHandleWithFunction:a], hb = [ps functionHandleWithFunction:b];
    if (!table || !ha || !hb) { printf("RESULT FAIL: missing table/handles\n"); return NO; }
    const NSUInteger n = 4096;
    id<MTLBuffer> out = [d newBufferWithLength:n * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [d newCommandQueue];
    if (!out || !q) { printf("RESULT FAIL: allocation\n"); return NO; }
    for (unsigned round = 0; round < 2; ++round) {
        [table setFunction:round ? hb : ha atIndex:0];
        [table setFunction:round ? ha : hb atIndex:1];
        memset(out.contents, 0xa5, n * sizeof(uint32_t));
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        [ce setBuffer:out offset:0 atIndex:0];
        [ce setVisibleFunctionTable:table atBufferIndex:1];
        [ce dispatchThreads:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
        [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: command buffer: %s\n",cb.error.localizedDescription.UTF8String); return NO; }
        const uint32_t *got = out.contents;
        for (uint32_t i=0; i<n; ++i) {
            uint32_t want = ((i & 1u) ^ round) ? i*3u : i+7u;
            if (got[i]!=want) { printf("RESULT FAIL: round %u index %u got %u expected %u\n",round,i,got[i],want); return NO; }
        }
        printf("round %u: checked %lu values with %s table slots\n",round,(unsigned long)n,round ? "swapped" : "original");
    }
    printf("RESULT PASS: 8192 dynamically selected visible function calls\n");
    return YES;
}
int main(void) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"NVIDIA"]) {
        printf("device: %s\n", d.name.UTF8String); fflush(stdout);
        @try { return run(d) ? 0 : 1; }
        @catch (NSException *e) { printf("RESULT FAIL: exception %s: %s\n",e.name.UTF8String,e.reason.UTF8String); return 1; }
    }
    printf("RESULT FAIL: NVIDIA device missing\n"); return 1;
} }
