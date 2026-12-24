/* Multi-head sink softmax: distinct buffers, shared allocation and in-place writes. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void sinks(device const char *src [[buffer(0)]], device const char *sink [[buffer(1)]],\n                  device float4 *dst [[buffer(2)]], uint3 group [[threadgroup_position_in_grid]],\n                  uint3 local [[thread_position_in_threadgroup]]) {\n    uint ti = local.x;\n    device const float *s = sink != src ? (device const float *)sink : nullptr;\n    uint row = group.x, head = group.y;\n    device const float4 *p = (device const float4 *)(src + (head * 2 + row) * 64);\n    float4 x = ti < 4 ? p[ti] * 0.1f : float4(-INFINITY);\n    float seed = s ? s[head] : -INFINITY;\n    float4 v = max(x, float4(seed));\n    float m = simd_max(max(max(v.x,v.y), max(v.z,v.w)));\n    float4 y = ti < 4 ? exp(x-m) : float4(0);\n    float den = simd_sum(y.x+y.y+y.z+y.w);\n    if (s) den += exp(s[head]-m);\n    if (ti < 4) dst[(head*2+row)*4+ti] = y / den;\n}\n";
int main(void) { @autoreleasepool {
    id<MTLDevice> d = nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"MX250"]) d=x;
    if (!d) { puts("RESULT FAIL: MX250 required"); return 2; }
    NSError *err=nil;
    id<MTLLibrary> l=[d newLibraryWithSource:source options:nil error:&err];
    id<MTLComputePipelineState> ps=l ? [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"sinks"] error:&err] : nil;
    if (!ps) { fprintf(stderr,"pipeline: %s\n",err.description.UTF8String); return 1; }
    id<MTLCommandQueue> q=[d newCommandQueue];
    const size_t n=1024, bytes=n*4;
    int fails=0;
    for (int shared=0;shared<2;shared++) for (int inplace=0;inplace<2;inplace++) for (int enabled=0;enabled<2;enabled++) {
        id<MTLBuffer> a=[d newBufferWithLength:shared ? 32768 : bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> s=shared ? a : [d newBufferWithLength:128 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o=inplace || shared ? a : [d newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        size_t so=shared ? 8192 : 0, oo=shared && !inplace ? 16384 : 0;
        if (!q || !a || !s || !o) return 1;
        float input[1024], seeds[32];
        for (size_t i=0;i<n;i++) input[i]=((int)(i*17%101)-50)*0.125f;
        for (int h=0;h<32;h++) seeds[h]=-2.0f+h*0.125f;
        memcpy(a.contents,input,bytes); memcpy((char *)s.contents+so,seeds,sizeof seeds);
        id<MTLCommandBuffer> cb=[q commandBuffer];
        id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
        [e setComputePipelineState:ps]; [e setBuffer:a offset:0 atIndex:0];
        [e setBuffer:enabled ? s : a offset:enabled ? so : 0 atIndex:1];
        [e setBuffer:o offset:oo atIndex:2];
        [e dispatchThreadgroups:MTLSizeMake(2,32,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        unsigned wrong=0; double maxerr=0;
        float *out=(float *)((char *)o.contents+oo);
        for (int h=0;h<32;h++) for (int r=0;r<2;r++) {
            double sum=enabled ? exp(seeds[h]) : 0;
            for (int i=0;i<16;i++) sum+=exp(input[(h*2+r)*16+i]*0.1f);
            for (int i=0;i<16;i++) {
                size_t at=(h*2+r)*16+i;
                double want=exp(input[at]*0.1f)/sum, error=fabs(out[at]-want);
                if (!isfinite(out[at]) || error>1e-6) { if (!wrong) fprintf(stderr,"first [%zu] got %g want %g\n",at,out[at],want); wrong++; }
                if (error>maxerr) maxerr=error;
            }
        }
        printf("shared=%d inplace=%d sinks=%d wrong=%u/1024 maxerr=%.9g status=%lu\n",shared,inplace,enabled,wrong,maxerr,(unsigned long)cb.status);
        fails+=wrong!=0 || cb.status!=MTLCommandBufferStatusCompleted;
    }
    printf("RESULT %s: 8 cases, 8192 values\n",fails ? "FAIL" : "PASS");
    return fails!=0;
} }
