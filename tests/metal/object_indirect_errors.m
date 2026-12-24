// Candidate-only: verify indirect scratch-limit errors, callbacks/events and healthy later draws.
// GPU execution requires a rollback baseline and the separately qualified candidate plugin.
// xcrun clang -arch x86_64 -fobjc-arc -O2 object_indirect_errors.m -framework Foundation -framework Metal -o object-indirect-errors
// API: https://developer.apple.com/documentation/metal/mtlrendercommandencoder/setobjectthreadgroupmemorylength(_:index:)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <string.h>

static BOOL run(id<MTLDevice> d) {
    const char *mode="indirect-errors";
    BOOL dynamic=strstr(mode,"dynamic")!=NULL, indirectMode=strstr(mode,"indirect")!=NULL;
    NSString *source=@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Params { uint4 color; uint count; uint salt; uint gx; uint gy; };\n"
        "struct Payload { uint4 color; uint tile; };\n"
        "struct V { float4 p [[position]]; };\n"
        "struct P { float4 color [[flat]]; };\n"
        "struct F { float4 p [[position]]; float4 color [[flat]]; };\n"
        "using M=mesh<V,P,4,2,topology::triangle>;\n"
        "[[object,max_total_threads_per_threadgroup(32)]] void object_plain(object_data Payload &p [[payload]],\n"
        " mesh_grid_properties grid, constant Params &a [[buffer(0)]], uint t [[thread_index_in_threadgroup]], uint3 g [[threadgroup_position_in_grid]]) {\n"
        " uint id=g.x+a.gx*(g.y+a.gy*g.z); if(t==0) { p.color=uint4((a.color.xyz+id*uint3(13,17,7))&255u,255); p.tile=id; grid.set_threadgroups_per_grid(uint3(1)); } }\n"
        "[[object,max_total_threads_per_threadgroup(32)]] void object_dynamic(object_data Payload &p [[payload]],\n"
        " mesh_grid_properties grid, constant Params &a [[buffer(0)]], threadgroup uint *x [[threadgroup(0)]],\n"
        " threadgroup uint4 *y [[threadgroup(1)]], uint t [[thread_index_in_threadgroup]], uint3 g [[threadgroup_position_in_grid]]) {\n"
        " uint id=g.x+a.gx*(g.y+a.gy*g.z); for(uint i=t;i<a.count;i+=32) { x[i]=i+a.salt+id*101; y[i]=uint4(i,a.color.x,t,a.salt^id); }\n"
        " threadgroup_barrier(mem_flags::mem_threadgroup);\n"
        " if(t==0) { bool ok=true; for(uint i=0;i<a.count;++i) ok &= x[i]==i+a.salt+id*101 && all(y[i]==uint4(i,a.color.x,i%32,a.salt^id));\n"
        " p.color=ok?uint4((a.color.xyz+id*uint3(13,17,7))&255u,255):uint4(255,0,255,255);\n"
        " p.tile=id; grid.set_threadgroups_per_grid(uint3(1)); } }\n"
        "[[mesh,max_total_threads_per_threadgroup(1)]] void payload_mesh(M out,object_data const Payload &p [[payload]]) {\n"
        " float lo=-1.0f+float(p.tile)*0.5f, hi=lo+0.5f; V a,b,c,e;\n"
        " a.p=float4(lo,-1,0,1); b.p=float4(hi,-1,0,1); c.p=float4(lo,1,0,1); e.p=float4(hi,1,0,1);\n"
        " out.set_vertex(0,a);out.set_vertex(1,b);out.set_vertex(2,c);out.set_vertex(3,e);\n"
        " out.set_index(0,0);out.set_index(1,1);out.set_index(2,2);out.set_index(3,2);out.set_index(4,1);out.set_index(5,3);\n"
        " P v;v.color=float4(p.color)/255.0f;out.set_primitive(0,v);out.set_primitive(1,v);out.set_primitive_count(2); }\n"
        "fragment float4 fs(F p [[stage_in]]) { return p.color; }\n"
        "kernel void write_groups(device uint *out [[buffer(0)]],constant uint *n [[buffer(1)]],uint i [[thread_position_in_grid]]) { out[i]=n[i]; }\n";
    NSError *error=nil;
    MTLCompileOptions *options=[MTLCompileOptions new];options.languageVersion=MTLLanguageVersion3_0;
    id<MTLLibrary> library=[d newLibraryWithSource:source options:options error:&error];
    if(!library) { printf("RESULT FAIL: library: %s\n",error.localizedDescription.UTF8String);return NO; }
    MTLMeshRenderPipelineDescriptor *pd=[MTLMeshRenderPipelineDescriptor new];
    pd.objectFunction=[library newFunctionWithName:dynamic?@"object_dynamic":@"object_plain"];
    pd.meshFunction=[library newFunctionWithName:@"payload_mesh"];pd.fragmentFunction=[library newFunctionWithName:@"fs"];
    pd.maxTotalThreadsPerObjectThreadgroup=32;pd.maxTotalThreadsPerMeshThreadgroup=1;pd.maxTotalThreadgroupsPerMeshGrid=1;
    pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline=[d newRenderPipelineStateWithMeshDescriptor:pd options:0 reflection:nil error:&error];
    if(!pipeline) { printf("RESULT FAIL: pipeline: %s\n",error.localizedDescription.UTF8String);return NO; }
    id<MTLCommandQueue> queue=[d newCommandQueue];
    MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:16 mipmapped:NO];
    td.storageMode=MTLStorageModePrivate;td.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> texture=[d newTextureWithDescriptor:td];
    id<MTLBuffer> readback=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> indirect=[d newBufferWithLength:64 options:MTLResourceStorageModePrivate];
    id<MTLComputePipelineState> writer=[d newComputePipelineStateWithFunction:[library newFunctionWithName:@"write_groups"] error:&error];
    if(!queue||!texture||!readback||!indirect||!writer) { puts("RESULT FAIL: allocation");return NO; }
    // Exceed the translator's 512-element fallback; small arrays mask a missing setter.
    const uint32_t shapes[7][3]={{4,1,1},{0,UINT32_MAX,UINT32_MAX},{16385,1,1},
        {129,129,1},{UINT32_MAX,UINT32_MAX,UINT32_MAX},{4,1,1},{1,0,UINT32_MAX}};
    unsigned errors=0, successful=0, heldWaiters=0;
    for(unsigned round=0;round<7;++round) {
        uint32_t groups[3];memcpy(groups,shapes[round],sizeof groups);
        BOOL zero=!groups[0]||!groups[1]||!groups[2];
        BOOL expectError=round>=2&&round<=4;
        uint32_t params[8]={31+round*19,73+round*11,121+round*7,255,8,0x1973+round*97,groups[0],groups[1]};
        memset(readback.contents,0xa5,readback.length);
        MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture=texture;rp.colorAttachments[0].loadAction=MTLLoadActionClear;
        rp.colorAttachments[0].storeAction=MTLStoreActionStore;rp.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0);
        id<MTLCommandBuffer> cb=[queue commandBuffer];
        if(!cb) { puts("RESULT FAIL: command buffer");return NO; }
        if(indirectMode) {
            id<MTLComputeCommandEncoder> ce=[cb computeCommandEncoder];
            if(!ce) { puts("RESULT FAIL: argument writer");return NO; }
            [ce setComputePipelineState:writer];[ce setBuffer:indirect offset:32 atIndex:0];[ce setBytes:groups length:sizeof(groups) atIndex:1];
            [ce dispatchThreads:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(3,1,1)];[ce endEncoding];
        }
        id<MTLRenderCommandEncoder> re=[cb renderCommandEncoderWithDescriptor:rp];
        if(!re) { puts("RESULT FAIL: render encoder");return NO; }
        [re setRenderPipelineState:pipeline];[re setObjectBytes:params length:sizeof(params) atIndex:0];
        if(dynamic) {
            [re setObjectThreadgroupMemoryLength:0 atIndex:0];
            [re setObjectThreadgroupMemoryLength:8*4 atIndex:0];
            [re setObjectThreadgroupMemoryLength:8*16 atIndex:1];
        }
        if(indirectMode) [re drawMeshThreadgroupsWithIndirectBuffer:indirect indirectBufferOffset:32 threadsPerObjectThreadgroup:MTLSizeMake(32,1,1) threadsPerMeshThreadgroup:MTLSizeMake(1,1,1)];
        else [re drawMeshThreadgroups:MTLSizeMake(groups[0],groups[1],groups[2]) threadsPerObjectThreadgroup:MTLSizeMake(32,1,1) threadsPerMeshThreadgroup:MTLSizeMake(1,1,1)];
        [re endEncoding];
        id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
        if(!blit) { puts("RESULT FAIL: blit encoder");return NO; }
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(64,16,1) toBuffer:readback destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:4096];
        [blit endEncoding];
        id<MTLSharedEvent> event=[d newSharedEvent];
        if(!event) { puts("RESULT FAIL: shared event");return NO; }
        [cb encodeSignalEvent:event value:1];
        __block unsigned completed=0;
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            (void)finished;__atomic_add_fetch(&completed,1,__ATOMIC_RELEASE);dispatch_semaphore_signal(done);
        }];
        [cb commit];[cb waitUntilCompleted];
        if(dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) ||
           __atomic_load_n(&completed,__ATOMIC_ACQUIRE)!=1) { puts("RESULT FAIL: completion handler");return NO; }
        if(expectError) {
            if(cb.status!=MTLCommandBufferStatusError ||
               ![cb.error.domain isEqualToString:MTLCommandBufferErrorDomain] ||
               cb.error.code!=MTLCommandBufferErrorOutOfMemory || event.signaledValue!=0) {
                printf("RESULT FAIL: overflow status %lu domain %s code %ld event %llu\n",
                    (unsigned long)cb.status,cb.error.domain.UTF8String,(long)cb.error.code,event.signaledValue);return NO;
            }
            ++errors;printf("round %u: explicit capacity error, one completion, event unsignalled\n",round);
            // A rejected signal must not leave a submit-ahead promise that lets another buffer run.
            id<MTLCommandQueue> waiterQueue=[d newCommandQueue];
            id<MTLBuffer> result=[d newBufferWithLength:12 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> waiter=[waiterQueue commandBuffer];
            if(!waiterQueue||!result||!waiter) { puts("RESULT FAIL: waiter allocation");return NO; }
            memset(result.contents,0xa5,12);
            [waiter encodeWaitForEvent:event value:1];
            id<MTLComputeCommandEncoder> ce=[waiter computeCommandEncoder];
            if(!ce) { puts("RESULT FAIL: waiter encoder");return NO; }
            uint32_t expected[3]={0x1739,round,0x3951};
            [ce setComputePipelineState:writer];[ce setBuffer:result offset:0 atIndex:0];
            [ce setBytes:expected length:sizeof expected atIndex:1];
            [ce dispatchThreads:MTLSizeMake(3,1,1) threadsPerThreadgroup:MTLSizeMake(3,1,1)];[ce endEncoding];
            dispatch_semaphore_t released=dispatch_semaphore_create(0);
            __block unsigned waiterCompletions=0;
            [waiter addCompletedHandler:^(id<MTLCommandBuffer> finished) {
                (void)finished;__atomic_add_fetch(&waiterCompletions,1,__ATOMIC_RELEASE);dispatch_semaphore_signal(released);
            }];
            [waiter commit];
            BOOL early=dispatch_semaphore_wait(released,dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC))==0;
            // Always release the dependency, even on a detected error; do not leave a live waiter behind.
            event.signaledValue=1;
            [waiter waitUntilCompleted];
            BOOL callback=early || dispatch_semaphore_wait(released,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC))==0;
            if(early||!callback||__atomic_load_n(&waiterCompletions,__ATOMIC_ACQUIRE)!=1||
               waiter.status!=MTLCommandBufferStatusCompleted||waiter.error||memcmp(result.contents,expected,12)) {
                puts("RESULT FAIL: failed indirect signal released a waiter early, or released waiter failed");return NO;
            }
            ++heldWaiters;printf("round %u: waiter held for 500 ms, explicitly released, 3 exact values and one completion\n",round);
            continue;
        }
        if(event.signaledValue!=1 || cb.error) { puts("RESULT FAIL: healthy event/error state");return NO; }
        ++successful;
        if(cb.status!=MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: command buffer: %s\n",cb.error.localizedDescription.UTF8String);return NO; }
        uint8_t *bytes=readback.contents;
        for(unsigned y=0;y<16;++y) for(unsigned x=0;x<64;++x) for(unsigned c=0;c<4;++c) {
            unsigned tile=x/16,delta=c==0?13:c==1?17:c==2?7:0;
            unsigned expected=zero?0:((params[c]+tile*delta)&255);
            if(bytes[y*256+x*4+c]!=expected) {
                printf("RESULT FAIL: %s round %u pixel %u,%u channel %u got %u expected %u\n",mode,round,x,y,c,bytes[y*256+x*4+c],expected);return NO;
            }
        }
        printf("round %u: checked 1024 %s pixels, four distinct payload tiles, count %u, zero %u\n",round,mode,8,zero);fflush(stdout);
    }
    if(errors!=3 || successful!=4 || heldWaiters!=3) { puts("RESULT FAIL: case counts");return NO; }
    puts("RESULT PASS: 3 explicit indirect-capacity errors, 4 healthy/zero draws, 4096 exact pixels, 7 completions, 3 held/released waiters and 9 exact waiter values");return YES;
}
int main(int argc,const char **argv) { @autoreleasepool {
    setvbuf(stdout,NULL,_IONBF,0);
    (void)argc;(void)argv;
    for(id<MTLDevice> d in MTLCopyAllDevices()) if([d.name containsString:@"MX250"]&&[d.name containsString:@"NVMTL"]) {
        printf("device: %s (%s)\n",d.name.UTF8String,NSStringFromClass([d class]).UTF8String);
        @try { return run(d)?0:1; }
        @catch(NSException *e) { printf("RESULT FAIL: exception %s: %s\n",e.name.UTF8String,e.reason.UTF8String);return 1; }
    }
    puts("RESULT FAIL: MX250 NVMTL device missing");return 1;
} }
