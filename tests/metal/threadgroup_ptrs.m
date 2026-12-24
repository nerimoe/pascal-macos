// Runtime-sized private table of nullable pointers into threadgroup scratch arrays.
// --compile-only validates Apple MSL/pipeline creation without GPU submission.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void shared_ptrs(device uint *out [[buffer(0)]], constant uint4 &cfg [[buffer(1)]], uint lane [[thread_position_in_threadgroup]]) {\n threadgroup uint scratch[2][256];\n for(uint j=lane;j<256;j+=64) { scratch[0][j]=100+3*j; scratch[1][j]=10000+7*j; }\n threadgroup_barrier(mem_flags::mem_threadgroup);\n threadgroup const uint *p[4];\n uint count=cfg.x,salt=cfg.z;\n for(uint n=0;n<count;++n) p[n]=n==cfg.y ? nullptr : &scratch[(n+salt)&1][(cfg.w ? 0 : n)*64];\n uint sum=0;\n for(uint n=0;n<count;++n) { uint index=(n+salt)%count; threadgroup const uint *q=p[index]; sum+=(q?q[lane]:0x13579u+index)*(1+index*3); }\n out[lane]=sum;\n}\n";

int main(int argc, const char **argv) { @autoreleasepool {
    const BOOL compileOnly=argc==2 && !strcmp(argv[1],"--compile-only");
    if (argc!=1 && !compileOnly) {
        fprintf(stderr,"usage: %s [--compile-only]\n",argv[0]); return 2;
    }
    id<MTLDevice> device=nil;
    if (compileOnly) device=MTLCreateSystemDefaultDevice();
    else for (id<MTLDevice> candidate in MTLCopyAllDevices())
        if ([candidate.name containsString:@"NVIDIA"]) device=candidate;
    if (!device) { puts("RESULT FAIL: required Metal device absent"); return 1; }
    printf("device: %s (%s)\n",device.name.UTF8String,object_getClassName(device));
    MTLCompileOptions *options=[MTLCompileOptions new]; options.languageVersion=MTLLanguageVersion3_0;
    NSError *error=nil;
    id<MTLLibrary> library=[device newLibraryWithSource:source options:options error:&error];
    id<MTLFunction> function=[library newFunctionWithName:@"shared_ptrs"];
    id<MTLComputePipelineState> pipeline=function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!pipeline) { printf("RESULT FAIL: pipeline: %s\n",error.localizedDescription.UTF8String ?: "missing function"); return 1; }
    if (compileOnly) { puts("RESULT COMPILE ONLY: valid threadgroup pointer-table MSL/pipeline; no GPU commands submitted"); return 0; }
    if (pipeline.maxTotalThreadsPerThreadgroup<64) { puts("RESULT FAIL: insufficient threadgroup size"); return 1; }
    id<MTLCommandQueue> queue=[device newCommandQueue];
    id<MTLBuffer> output=[device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    if (!queue || !output.contents) { puts("RESULT FAIL: allocation"); return 1; }
    unsigned cases=0;
    for (unsigned alias=0;alias<2;++alias) for (unsigned view=0;view<2;++view)
    for (unsigned count=0;count<=4;++count) for (unsigned nullSlot=0;nullSlot<6;++nullSlot)
    for (unsigned salt=0;salt<4;++salt) {
        uint32_t cfg[4]={count,nullSlot==5?99:nullSlot,salt,alias};
        const NSUInteger outputOffset=view?32:0;
        memset(output.contents,0xa5,output.length);
        id<MTLCommandBuffer> cb=[queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder=[cb computeCommandEncoder];
        if (!cb || !encoder) { puts("RESULT FAIL: encoding allocation"); return 1; }
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:output offset:outputOffset atIndex:0];
        [encoder setBytes:cfg length:sizeof(cfg) atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [encoder endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted || cb.error) {
            printf("RESULT FAIL: command buffer count=%u nil=%u: %s\n",count,nullSlot,cb.error.localizedDescription.UTF8String ?: "not completed"); return 1;
        }
        unsigned wrong=0;
        for (unsigned lane=0;lane<64;++lane) {
            uint32_t expected=0;
            for (unsigned n=0;n<count;++n) {
                unsigned index=(n+salt)%count;
                unsigned j=(alias?0:index)*64+lane;
                uint32_t value=index==cfg[1] ? 0x13579u+index :
                    ((index+salt)&1 ? 10000+7*j : 100+3*j);
                expected+=value*(1+index*3);
            }
            uint32_t got=((const uint32_t *)((const char *)output.contents+outputOffset))[lane];
            if (got!=expected && wrong++==0) printf("mismatch lane=%u got=%u expected=%u\n",lane,got,expected);
        }
        unsigned guardWrong=0;
        for (unsigned word=0;word<output.length/sizeof(uint32_t);++word) {
            if (word>=outputOffset/4 && word<outputOffset/4+64) continue;
            if (((const uint32_t *)output.contents)[word]!=0xa5a5a5a5u) ++guardWrong;
        }
        printf("count=%u nil=%u alias=%u view=%u salt=%u wrong=%u/64 guard_wrong=%u/64\n",count,cfg[1],alias,view,salt,wrong,guardWrong); fflush(stdout);
        if (wrong || guardWrong) { puts("RESULT FAIL: threadgroup pointer-table values; stopped at first failing dispatch"); return 1; }
        ++cases;
    }
    printf("RESULT PASS: %u cases, %u exact threadgroup pointer-table values\n",cases,cases*64);
    return 0;
} }
