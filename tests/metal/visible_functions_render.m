#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>

static BOOL run(id<MTLDevice> d, BOOL vertex) {
    if (!d.supportsFunctionPointersFromRender) { puts("RESULT SKIP: supportsFunctionPointersFromRender=NO"); return NO; }
    const char *stage = vertex ? "vertex" : "fragment";
    printf("stage: %s\n", stage); fflush(stdout);
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "[[visible]] uint add7(uint x) { return x+7u; }\n"
        "[[visible]] uint mul3(uint x) { return x*3u; }\n";
    src = [src stringByAppendingString:vertex ?
        @"struct V { float4 p [[position]]; float size [[point_size]]; uint v [[flat]]; };\n"
        "vertex V vs(uint i [[vertex_id]], visible_function_table<uint(uint)> f [[buffer(1)]]) {\n"
        " V o; o.p=float4((float(i%32u)+0.5f)/16.0f-1.0f,1.0f-(float(i/32u)+0.5f)/4.0f,0,1);\n"
        " o.size=1.0f; o.v=f[i&1u](i)&255u; return o; }\n"
        "fragment float4 fs(V i [[stage_in]]) { return float4(float(i.v)/255.0f,0,0,1); }\n" :
        @"vertex float4 vs(uint i [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0,1); }\n"
        "fragment float4 fs(float4 p [[position]], visible_function_table<uint(uint)> f [[buffer(1)]]) {\n"
        " uint i=uint(p.x)+32u*uint(p.y); uint v=f[i&1u](i)&255u; return float4(float(v)/255.0f,0,0,1); }\n"];
    NSError *err=nil;
    MTLCompileOptions *o=[MTLCompileOptions new]; o.languageVersion=MTLLanguageVersion3_0;
    id<MTLLibrary> lib=[d newLibraryWithSource:src options:o error:&err];
    if (!lib) { printf("RESULT FAIL: library: %s\n",err.localizedDescription.UTF8String); return NO; }
    id<MTLFunction> a=[lib newFunctionWithName:@"add7"],b=[lib newFunctionWithName:@"mul3"];
    MTLRenderPipelineDescriptor *pd=[MTLRenderPipelineDescriptor new];
    pd.vertexFunction=[lib newFunctionWithName:@"vs"]; pd.fragmentFunction=[lib newFunctionWithName:@"fs"];
    if (!a || !b || !pd.vertexFunction || !pd.fragmentFunction) { puts("RESULT FAIL: missing function"); return NO; }
    pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    if (vertex) pd.inputPrimitiveTopology=MTLPrimitiveTopologyClassPoint;
    MTLLinkedFunctions *lf=[MTLLinkedFunctions new]; lf.functions=@[a,b];
    if (vertex) pd.vertexLinkedFunctions=lf; else pd.fragmentLinkedFunctions=lf;
    id<MTLRenderPipelineState> ps=[d newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) { printf("RESULT FAIL: pipeline: %s\n",err.localizedDescription.UTF8String); return NO; }
    MTLVisibleFunctionTableDescriptor *td=[MTLVisibleFunctionTableDescriptor visibleFunctionTableDescriptor]; td.functionCount=2;
    MTLRenderStages renderStage=vertex?MTLRenderStageVertex:MTLRenderStageFragment;
    id<MTLVisibleFunctionTable> table=[ps newVisibleFunctionTableWithDescriptor:td stage:renderStage];
    id<MTLFunctionHandle> ha=[ps functionHandleWithFunction:a stage:renderStage],hb=[ps functionHandleWithFunction:b stage:renderStage];
    if (!table || !ha || !hb) { puts("RESULT FAIL: table/handles"); return NO; }
    MTLTextureDescriptor *texd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:8 mipmapped:NO];
    texd.storageMode=MTLStorageModePrivate; texd.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> tex=[d newTextureWithDescriptor:texd];
    id<MTLBuffer> readback=[d newBufferWithLength:256*8 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q=[d newCommandQueue];
    if (!tex || !readback || !q) { puts("RESULT FAIL: allocation"); return NO; }
    for (unsigned round=0; round<2; ++round) {
        [table setFunction:round?hb:ha atIndex:0]; [table setFunction:round?ha:hb atIndex:1];
        memset(readback.contents,0xa5,readback.length);
        MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture=tex; rp.colorAttachments[0].loadAction=MTLLoadActionClear;
        rp.colorAttachments[0].storeAction=MTLStoreActionStore; rp.colorAttachments[0].clearColor=MTLClearColorMake(0,0,1,1);
        id<MTLCommandBuffer> cb=[q commandBuffer]; id<MTLRenderCommandEncoder> re=[cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:ps];
        if (vertex) [re setVertexVisibleFunctionTable:table atBufferIndex:1];
        else [re setFragmentVisibleFunctionTable:table atBufferIndex:1];
        [re drawPrimitives:vertex?MTLPrimitiveTypePoint:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertex?256:3]; [re endEncoding];
        id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
        [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(32,8,1) toBuffer:readback destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256*8];
        [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: command buffer: %s\n",cb.error.localizedDescription.UTF8String); return NO; }
        const uint8_t *p=readback.contents;
        for (unsigned y=0; y<8; ++y) for (unsigned x=0; x<32; ++x) {
            unsigned i=x+32*y, want=(((i&1u)^round)?i*3u:i+7u)&255u; const uint8_t *v=p+y*256+x*4;
            if (v[0]!=want || v[1] || v[2] || v[3]!=255) {
                printf("RESULT FAIL: round %u pixel %u,%u got %u,%u,%u,%u expected %u,0,0,255\n",round,x,y,v[0],v[1],v[2],v[3],want); return NO;
            }
        }
        printf("round %u: checked 256 %s pixels with %s table slots\n",round,stage,round?"swapped":"original");
    }
    printf("STAGE PASS: 512 pixels with dynamically selected %s functions\n",stage); return YES;
}
int main(void) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"MX250"] && [d.name containsString:@"NVMTL"]) {
        printf("device: %s\n",d.name.UTF8String); fflush(stdout);
        @try {
            if (!run(d,NO) || !run(d,YES)) return 1;
            puts("RESULT PASS: 1024 pixels with dynamically selected fragment and vertex functions"); return 0;
        } @catch(NSException *e) { printf("RESULT FAIL: exception %s: %s\n",e.name.UTF8String,e.reason.UTF8String); return 1; }
    }
    puts("RESULT FAIL: MX250 NVMTL device missing"); return 1;
} }
