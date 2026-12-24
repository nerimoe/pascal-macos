/* Check float4 accesses through binding offsets and run-time byte offsets. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

int main(void) { @autoreleasepool {
    id<MTLDevice> d=nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"MX250"]) d=x;
    if (!d) { puts("RESULT FAIL: MX250 required"); return 2; }
    NSString *source=@"#include <metal_stdlib>\nusing namespace metal;\nkernel void views(device const char *src [[buffer(0)]], device char *dst [[buffer(1)]], constant uint2 &off [[buffer(2)]], uint i [[thread_position_in_grid]]) { float4 v=((device const float4 *)(src+off.x))[i]; ((device float4 *)(dst+off.y))[i]=v*2.0f+1.0f; }";
    NSError *error=nil;
    id<MTLLibrary> l=[d newLibraryWithSource:source options:nil error:&error];
    id<MTLComputePipelineState> p=l ? [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"views"] error:&error] : nil;
    if (!p) { fprintf(stderr,"pipeline: %s\n",error.description.UTF8String); return 1; }
    id<MTLCommandQueue> q=[d newCommandQueue];
    id<MTLBuffer> a=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    if (!q || !a || !b) return 1;
    for (unsigned internal=0;internal<2;internal++) for (unsigned in=0;in<16;in+=4) for (unsigned out=0;out<16;out+=4) {
        for (unsigned i=0;i<1024;i++) ((float *)a.contents)[i]=(int)(i*13%101)-50;
        memset(b.contents,0xcd,4096);
        uint32_t offsets[2]={internal ? in : 0,internal ? out : 0};
        id<MTLCommandBuffer> cb=[q commandBuffer];
        id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
        [e setComputePipelineState:p]; [e setBuffer:a offset:internal ? 0 : in atIndex:0];
        [e setBuffer:b offset:internal ? 0 : out atIndex:1]; [e setBytes:offsets length:sizeof offsets atIndex:2];
        [e dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        unsigned wrong=0;
        for (unsigned i=0;i<256;i++) {
            float want=((float *)a.contents)[in/4+i]*2+1,got=((float *)b.contents)[out/4+i];
            wrong+=!isfinite(got) || got!=want;
        }
        printf("internal=%u in=%u out=%u wrong=%u/256 status=%lu\n",internal,in,out,wrong,(unsigned long)cb.status);
        fflush(stdout);
        if (wrong || cb.status!=MTLCommandBufferStatusCompleted) {
            fprintf(stderr,"GPU error: %s\n",cb.error.description.UTF8String);
            puts("RESULT FAIL: unaligned float4 access"); return 1;
        }
    }
    puts("RESULT PASS: 32 cases, 8192 values; float4 binding and internal byte offsets");
    return 0;
} }
