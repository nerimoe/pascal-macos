#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>

static BOOL run(id<MTLDevice> d) {
    if (!d.supportsDynamicLibraries) { printf("RESULT SKIP: supportsDynamicLibraries=NO\n"); return NO; }
    if (!d.supportsRenderDynamicLibraries) { puts("RESULT SKIP: supportsRenderDynamicLibraries=NO"); return NO; }
    NSError *err = nil;
    MTLCompileOptions *ko = [MTLCompileOptions new]; ko.languageVersion = MTLLanguageVersion3_0;
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "uint transform(uint x);\n"
        "kernel void apply(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) { out[i] = transform(i); }\n"
        "vertex float4 vs_full(uint i [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0,1); }\n"
        "fragment uint fs_dynamic(float4 p [[position]]) { return transform(uint(p.x)+32u*uint(p.y)); }\n"
        "struct V { float4 p [[position]]; float size [[point_size]]; uint v [[flat]]; };\n"
        "vertex V vs_dynamic(uint i [[vertex_id]]) { V o;\n"
        " o.p=float4((float(i%32u)+0.5f)/16.0f-1.0f,1.0f-(float(i/32u)+0.5f)/4.0f,0,1);\n"
        " o.size=1.0f; o.v=transform(i); return o; }\n"
        "fragment uint fs_value(V i [[stage_in]]) { return i.v; }\n";
    id<MTLLibrary> kl = nil;
    id<MTLFunction> fn = nil;
    const NSUInteger n = 4096;
    id<MTLBuffer> out = [d newBufferWithLength:n*sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [d newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:32 height:8 mipmapped:NO];
    td.storageMode=MTLStorageModePrivate; td.usage=MTLTextureUsageRenderTarget;
    id<MTLTexture> texture=[d newTextureWithDescriptor:td];
    id<MTLBuffer> pixels=[d newBufferWithLength:256*8 options:MTLResourceStorageModeShared];
    if (!out || !q || !texture || !pixels) { printf("RESULT FAIL: allocation\n"); return NO; }
    for (unsigned round=0; round<2; ++round) {
        unsigned mul = round ? 9u : 5u, add = round ? 17u : 11u;
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion3_0; o.libraryType = MTLLibraryTypeDynamic;
        o.installName = @"@executable_path/mx250-transform.metallib";
        NSString *body = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nuint transform(uint x) { return x * %uu + %uu; }\n",mul,add];
        id<MTLLibrary> library = [d newLibraryWithSource:body options:o error:&err];
        if (!library) { printf("RESULT FAIL: dynamic library compile: %s\n",err.localizedDescription.UTF8String); return NO; }
        id<MTLDynamicLibrary> dynamic = [d newDynamicLibrary:library error:&err];
        if (!dynamic) { printf("RESULT FAIL: dynamic object: %s\n",err.localizedDescription.UTF8String); return NO; }
        if (round==0) {
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mx250-dynamic-%@.metallib",NSUUID.UUID.UUIDString]];
            NSURL *url = [NSURL fileURLWithPath:path];
            if (![dynamic serializeToURL:url error:&err]) { printf("RESULT FAIL: serialize: %s\n",err.localizedDescription.UTF8String); return NO; }
            dynamic = [d newDynamicLibraryWithURL:url error:&err];
            [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
            if (!dynamic) { printf("RESULT FAIL: reload: %s\n",err.localizedDescription.UTF8String); return NO; }
        }
        if (round==0) {
            ko.libraries = @[dynamic];
            kl = [d newLibraryWithSource:src options:ko error:&err];
            fn = [kl newFunctionWithName:@"apply"];
            if (!fn) { printf("RESULT FAIL: kernel library: %s\n",err.localizedDescription.UTF8String); return NO; }
        }
        MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
        pd.computeFunction = fn; pd.preloadedLibraries = @[dynamic];
        id<MTLComputePipelineState> ps = [d newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&err];
        if (!ps) { printf("RESULT FAIL: linked pipeline: %s\n",err.localizedDescription.UTF8String); return NO; }
        memset(out.contents,0xa5,n*sizeof(uint32_t));
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps]; [ce setBuffer:out offset:0 atIndex:0];
        [ce dispatchThreads:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];
        [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.status!=MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: command buffer: %s\n",cb.error.localizedDescription.UTF8String); return NO; }
        const uint32_t *got=out.contents;
        for (uint32_t i=0; i<n; ++i) if (got[i]!=i*mul+add) {
            printf("RESULT FAIL: round %u index %u got %u expected %u\n",round,i,got[i],i*mul+add); return NO;
        }
        printf("round %u: checked 4096 dynamic-library values (%u*x+%u, %s)\n",round,mul,add,round ? "new object" : "serialized and reloaded");
        for (unsigned vertex=0; vertex<2; ++vertex) {
            const char *stage=vertex?"vertex":"fragment";
            printf("stage: %s dynamic library, round %u\n",stage,round); fflush(stdout);
            MTLRenderPipelineDescriptor *rp=[MTLRenderPipelineDescriptor new];
            rp.vertexFunction=[kl newFunctionWithName:vertex?@"vs_dynamic":@"vs_full"];
            rp.fragmentFunction=[kl newFunctionWithName:vertex?@"fs_value":@"fs_dynamic"];
            rp.colorAttachments[0].pixelFormat=MTLPixelFormatR32Uint;
            if (vertex) {
                rp.inputPrimitiveTopology=MTLPrimitiveTopologyClassPoint;
                rp.vertexPreloadedLibraries=@[dynamic];
            } else rp.fragmentPreloadedLibraries=@[dynamic];
            id<MTLRenderPipelineState> renderPS=[d newRenderPipelineStateWithDescriptor:rp error:&err];
            if (!renderPS) { printf("RESULT FAIL: %s linked pipeline: %s\n",stage,err.description.UTF8String); return NO; }
            memset(pixels.contents,0xa5,pixels.length);
            MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture=texture;
            pass.colorAttachments[0].loadAction=MTLLoadActionClear;
            pass.colorAttachments[0].storeAction=MTLStoreActionStore;
            pass.colorAttachments[0].clearColor=MTLClearColorMake(99,0,0,1);
            cb=[q commandBuffer];
            id<MTLRenderCommandEncoder> render=[cb renderCommandEncoderWithDescriptor:pass];
            [render setRenderPipelineState:renderPS];
            [render drawPrimitives:vertex?MTLPrimitiveTypePoint:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertex?256:3];
            [render endEncoding];
            id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(32,8,1)
                        toBuffer:pixels destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256*8];
            [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
            if (cb.status!=MTLCommandBufferStatusCompleted) { printf("RESULT FAIL: %s command buffer: %s\n",stage,cb.error.description.UTF8String); return NO; }
            for (uint32_t i=0; i<256; ++i) {
                uint32_t got=*(uint32_t *)((uint8_t *)pixels.contents+(i/32)*256+(i%32)*sizeof(uint32_t));
                if (got!=i*mul+add) { printf("RESULT FAIL: %s round %u pixel %u got %u expected %u\n",stage,round,i,got,i*mul+add); return NO; }
            }
            printf("round %u: checked 256 %s dynamic-library pixels\n",round,stage);
        }
    }
    printf("RESULT PASS: 8192 compute values and 1024 render pixels with two dynamic-library implementations\n"); return YES;
}
int main(void) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"MX250"] && [d.name containsString:@"NVMTL"]) {
        printf("device: %s\n",d.name.UTF8String); fflush(stdout);
        @try { return run(d) ? 0 : 1; }
        @catch (NSException *e) { printf("RESULT FAIL: exception %s: %s\n",e.name.UTF8String,e.reason.UTF8String); return 1; }
    }
    printf("RESULT FAIL: MX250 NVMTL device missing\n"); return 1;
} }
