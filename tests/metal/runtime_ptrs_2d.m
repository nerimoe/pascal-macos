// Runtime row/column bounds and indices must preserve a private 2D pointer table.
// --compile-only validates Apple MSL/pipeline creation without GPU submission.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
"kernel void pointers_2d(device const uint *a [[buffer(0)]],\n"
" device const uint *b [[buffer(1)]], device uint *out [[buffer(2)]],\n"
" constant uint4 &cfg [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
" device const uint *p[3][4];\n"
" uint rows=cfg.x, cols=cfg.y, salt=cfg.z;\n"
" for(uint r=0;r<rows;++r) for(uint c=0;c<cols;++c) {\n"
"  uint slot=r*4+c;\n"
"  p[r][c]=(slot+salt)%5==2 ? nullptr : (((r+c+salt)&1) ? b : a)+slot*64;\n"
" }\n"
" uint sum=0;\n"
" for(uint r=0;r<rows;++r) for(uint c=0;c<cols;++c) {\n"
"  uint rr=(r+salt)%rows, cc=(c+salt)%cols;\n"
"  device const uint *q=p[rr][cc];\n"
"  uint value=q ? q[i] : (0x13579u+rr*4+cc);\n"
"  sum+=value*(1+rr*7+cc*3);\n"
" }\n"
" out[i]=sum;\n"
"}\n";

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
    id<MTLFunction> function=[library newFunctionWithName:@"pointers_2d"];
    id<MTLComputePipelineState> pipeline=function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!pipeline) { printf("RESULT FAIL: pipeline: %s\n",error.localizedDescription.UTF8String ?: "missing function"); return 1; }
    if (compileOnly) { puts("RESULT COMPILE ONLY: valid 2D pointer-table MSL/pipeline; no GPU commands submitted"); return 0; }
    if (pipeline.maxTotalThreadsPerThreadgroup<64) { puts("RESULT FAIL: insufficient threadgroup size"); return 1; }
    id<MTLCommandQueue> queue=[device newCommandQueue];
    id<MTLBuffer> a=[device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b=[device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> output=[device newBufferWithLength:64*sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!queue || !a.contents || !b.contents || !output.contents) { puts("RESULT FAIL: allocation"); return 1; }
    for (unsigned i=0;i<1024;++i) {
        ((uint32_t *)a.contents)[i]=100+3*i;
        ((uint32_t *)b.contents)[i]=10000+7*i;
    }
    unsigned cases=0;
    for (unsigned alias=0;alias<2;++alias) for (unsigned view=0;view<2;++view)
    for (unsigned rows=0;rows<=3;++rows) for (unsigned cols=0;cols<=4;++cols) {
        uint32_t cfg[4]={rows,cols,1+3*view+alias,0};
        const NSUInteger aOffset=view?16:0,bOffset=view?32:0;
        memset(output.contents,0xa5,output.length);
        id<MTLCommandBuffer> cb=[queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder=[cb computeCommandEncoder];
        if (!cb || !encoder) { puts("RESULT FAIL: encoding allocation"); return 1; }
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:a offset:aOffset atIndex:0];
        [encoder setBuffer:alias?a:b offset:bOffset atIndex:1];
        [encoder setBuffer:output offset:0 atIndex:2];
        [encoder setBytes:cfg length:sizeof(cfg) atIndex:3];
        [encoder dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [encoder endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted || cb.error) {
            printf("RESULT FAIL: command buffer rows=%u cols=%u: %s\n",rows,cols,cb.error.localizedDescription.UTF8String ?: "not completed"); return 1;
        }
        unsigned wrong=0;
        for (unsigned lane=0;lane<64;++lane) {
            uint32_t expected=0;
            for (unsigned r=0;r<rows;++r) for (unsigned c=0;c<cols;++c) {
                unsigned slot=r*4+c;
                BOOL second=(r+c+cfg[2])&1;
                const uint32_t *data=second ? (alias?a.contents:b.contents) : a.contents;
                unsigned offset=(unsigned)(second?bOffset:aOffset)/sizeof(uint32_t);
                uint32_t value=(slot+cfg[2])%5==2 ? 0x13579u+slot : data[offset+slot*64+lane];
                expected+=value*(1+r*7+c*3);
            }
            uint32_t got=((const uint32_t *)output.contents)[lane];
            if (got!=expected && wrong++==0) printf("mismatch lane=%u got=%u expected=%u\n",lane,got,expected);
        }
        printf("rows=%u cols=%u alias=%u view=%u salt=%u wrong=%u/64\n",rows,cols,alias,view,cfg[2],wrong); fflush(stdout);
        if (wrong) { puts("RESULT FAIL: 2D pointer-table values; stopped at first failing dispatch"); return 1; }
        ++cases;
    }
    printf("RESULT PASS: %u cases, %u exact 2D pointer-table values\n",cases,cases*64);
    return 0;
} }
