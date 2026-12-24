#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <string.h>

static BOOL run(id<MTLDevice> d, int selectedMode) {
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 p [[position]]; };\n"
        "struct P { float4 color [[flat]]; };\n"
        "struct F { float4 p [[position]]; float4 color [[flat]]; };\n"
        "struct Payload { uint4 color; };\n"
        "using M = mesh<V, P, 3, 1, topology::triangle>;\n"
        "[[mesh, max_total_threads_per_threadgroup(1)]] void direct_mesh(M out, constant uint4 &c [[buffer(0)]], uint3 group [[threadgroup_position_in_grid]]) {\n"
        " V a,b,e; a.p=float4(-1,-1,0,1); b.p=float4(3,-1,0,1); e.p=float4(-1,3,0,1);\n"
        " out.set_vertex(0,a); out.set_vertex(1,b); out.set_vertex(2,e);\n"
        " out.set_index(0,0); out.set_index(1,1); out.set_index(2,2);\n"
        " P p; p.color=float4(c)/255.0f; out.set_primitive(0,p); out.set_primitive_count(group.x == c.x % 3 && group.y == 1 ? 1 : 0); }\n"
        "[[object, max_total_threads_per_threadgroup(1)]] void object_stage(object_data Payload &p [[payload]],\n"
        " mesh_grid_properties grid, constant uint4 &c [[buffer(0)]]) {\n"
        " p.color=c; grid.set_threadgroups_per_grid(uint3(3,2,1)); }\n"
        "[[mesh, max_total_threads_per_threadgroup(1)]] void payload_mesh(M out, object_data const Payload &payload [[payload]], uint3 group [[threadgroup_position_in_grid]]) {\n"
        " V a,b,e; a.p=float4(-1,-1,0,1); b.p=float4(3,-1,0,1); e.p=float4(-1,3,0,1);\n"
        " out.set_vertex(0,a); out.set_vertex(1,b); out.set_vertex(2,e);\n"
        " out.set_index(0,0); out.set_index(1,1); out.set_index(2,2);\n"
        " P p; p.color=float4(payload.color)/255.0f; out.set_primitive(0,p); out.set_primitive_count(group.x == payload.color.x % 3 && group.y == 1 ? 1 : 0); }\n"
        "kernel void write_groups(device uint *out [[buffer(0)]], constant uint *groups [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i]=groups[i]; }\n"
        "fragment float4 fs(F p [[stage_in]]) { return p.color; }\n";
    NSError *error=nil;
    MTLCompileOptions *options=[MTLCompileOptions new]; options.languageVersion=MTLLanguageVersion3_0;
    id<MTLLibrary> library=[d newLibraryWithSource:source options:options error:&error];
    if (!library) { printf("RESULT FAIL: library: %s\n",error.localizedDescription.UTF8String); return NO; }
    id<MTLCommandQueue> queue=[d newCommandQueue];
    MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:8 mipmapped:NO];
    td.storageMode=MTLStorageModePrivate; td.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> texture=[d newTextureWithDescriptor:td];
    id<MTLBuffer> readback=[d newBufferWithLength:256*8 options:MTLResourceStorageModeShared];
    uint32_t groups[3]={3,2,1};
    id<MTLBuffer> indirect=[d newBufferWithLength:32 options:MTLResourceStorageModePrivate];
    id<MTLComputePipelineState> writer=[d newComputePipelineStateWithFunction:[library newFunctionWithName:@"write_groups"] error:&error];
    if (!queue || !texture || !readback || !indirect || !writer) { puts("RESULT FAIL: allocation"); return NO; }
    for (unsigned mode=0; mode<3; ++mode) {
        if (selectedMode>=0 && mode!=(unsigned)selectedMode) continue;
        const char *name=mode==0?"mesh direct":mode==1?"mesh indirect":"object payload + mesh direct";
        printf("mode: %s\n",name); fflush(stdout);
        MTLMeshRenderPipelineDescriptor *pd=[MTLMeshRenderPipelineDescriptor new];
        pd.meshFunction=[library newFunctionWithName:mode==2?@"payload_mesh":@"direct_mesh"];
        if (mode==2) pd.objectFunction=[library newFunctionWithName:@"object_stage"];
        pd.fragmentFunction=[library newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        pd.maxTotalThreadsPerMeshThreadgroup=1;
        if (mode==2) { pd.maxTotalThreadsPerObjectThreadgroup=1; pd.maxTotalThreadgroupsPerMeshGrid=6; }
        if (!pd.meshFunction || !pd.fragmentFunction || (mode==2 && !pd.objectFunction)) { puts("RESULT FAIL: missing shader function"); return NO; }
        id<MTLRenderPipelineState> pipeline=[d newRenderPipelineStateWithMeshDescriptor:pd options:MTLPipelineOptionNone reflection:nil error:&error];
        if (!pipeline) { printf("RESULT FAIL: pipeline: %s\n",error.localizedDescription.UTF8String); return NO; }
        for (unsigned round=0; round<3; ++round) {
            uint32_t color[4]={43+round*91+mode*7,102-round*49,211-mode*31,255};
            uint32_t expected[4]; memcpy(expected,color,sizeof(expected));
            groups[0]=(mode==1 && round==2)?0:3;
            if (mode==1 && round==2) memset(expected,0,sizeof(expected));
            memset(readback.contents,0xa5,readback.length);
            MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture=texture; rp.colorAttachments[0].loadAction=MTLLoadActionClear;
            rp.colorAttachments[0].storeAction=MTLStoreActionStore; rp.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0);
            id<MTLCommandBuffer> cb=[queue commandBuffer];
            if (mode==1) {
                id<MTLComputeCommandEncoder> ce=[cb computeCommandEncoder];
                if (!ce) { puts("RESULT FAIL: indirect argument writer"); return NO; }
                [ce setComputePipelineState:writer]; [ce setBuffer:indirect offset:16 atIndex:0];
                [ce setBytes:groups length:sizeof(groups) atIndex:1];
                [ce dispatchThreads:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(3,1,1)]; [ce endEncoding];
            }
            id<MTLRenderCommandEncoder> re=[cb renderCommandEncoderWithDescriptor:rp];
            if (!cb || !re) { puts("RESULT FAIL: command encoding allocation"); return NO; }
            [re setRenderPipelineState:pipeline];
            if (mode==2) [re setObjectBytes:color length:sizeof(color) atIndex:0];
            else [re setMeshBytes:color length:sizeof(color) atIndex:0];
            if (mode==1) [re drawMeshThreadgroupsWithIndirectBuffer:indirect indirectBufferOffset:16 threadsPerObjectThreadgroup:MTLSizeMake(1,1,1) threadsPerMeshThreadgroup:MTLSizeMake(1,1,1)];
            else [re drawMeshThreadgroups:(mode==2?MTLSizeMake(1,1,1):MTLSizeMake(3,2,1)) threadsPerObjectThreadgroup:MTLSizeMake(1,1,1) threadsPerMeshThreadgroup:MTLSizeMake(1,1,1)];
            [re endEncoding];
            id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
            if (!blit) { puts("RESULT FAIL: blit encoder"); return NO; }
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(32,8,1) toBuffer:readback destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256*8];
            [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status!=MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: command buffer: %s\n",cb.error.localizedDescription.UTF8String); return NO; }
            const uint8_t *bytes=readback.contents;
            for (unsigned y=0;y<8;++y) for (unsigned x=0;x<32;++x) for (unsigned c=0;c<4;++c) {
                uint8_t got=bytes[y*256+x*4+c];
                if (got!=expected[c]) { printf("RESULT FAIL: %s round %u pixel %u,%u channel %u got %u expected %u\n",name,round,x,y,c,got,expected[c]); return NO; }
            }
            printf("round %u: checked 256 %s pixels with color %u,%u,%u,%u\n",round,name,expected[0],expected[1],expected[2],expected[3]); fflush(stdout);
        }
    }
    if (selectedMode<0) puts("RESULT PASS: 2304 mesh/object pixels across three draw paths, binding updates, GPU-written private arguments, multi-group output and zero indirect work");
    else printf("RESULT PASS: selected mode %d checked 768 pixels\n",selectedMode);
    return YES;
}
int main(int argc, const char **argv) { @autoreleasepool {
    int selectedMode=-1;
    if (argc==2 && strlen(argv[1])==1 && argv[1][0]>='0' && argv[1][0]<='2') selectedMode=argv[1][0]-'0';
    else if (argc!=1) { fprintf(stderr,"usage: %s [0|1|2] (direct|indirect|object)\n",argv[0]); return 2; }
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"MX250"] && [d.name containsString:@"NVMTL"]) {
        printf("device: %s\n",d.name.UTF8String); fflush(stdout);
        @try { return run(d,selectedMode)?0:1; }
        @catch(NSException *e) { printf("RESULT FAIL: exception %s: %s\n",e.name.UTF8String,e.reason.UTF8String); return 1; }
    }
    puts("RESULT FAIL: MX250 NVMTL device missing"); return 1;
} }
