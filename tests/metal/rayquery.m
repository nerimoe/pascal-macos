// Qualify compute, fragment and vertex ray queries with CPU-checked hits/misses.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>

static void waitok(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "RESULT FAIL: GPU command: %s\n", cb.error.description.UTF8String);
        exit(1);
    }
}

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([d.name containsString:@"MX250"] && [d.name containsString:@"NVMTL"]) dev = d;
    if (!dev) return 2;
    printf("device: %s; supportsRaytracing=%d\n", dev.name.UTF8String, dev.supportsRaytracing);
    if (!dev.supportsRaytracing) {
        fprintf(stderr, "RESULT UNSUPPORTED: ray queries\n");
        return 2;
    }
    const float vertices[] = {0,0,0, 1,0,0, 0,1,0};
    id<MTLBuffer> vb = [dev newBufferWithBytes:vertices length:sizeof(vertices)
                                    options:MTLResourceStorageModeShared];
    MTLAccelerationStructureTriangleGeometryDescriptor *tri = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    tri.vertexBuffer = vb;
    tri.vertexFormat = MTLAttributeFormatFloat3;
    tri.vertexStride = 3 * sizeof(float);
    tri.triangleCount = 1;
    tri.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor *desc = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[tri];
    MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    if (!vb || !sizes.accelerationStructureSize || !sizes.buildScratchBufferSize ||
        sizes.accelerationStructureSize > 64*1024*1024 || sizes.buildScratchBufferSize > 64*1024*1024) return 1;
    id<MTLAccelerationStructure> as = [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:sizes.buildScratchBufferSize options:MTLResourceStorageModePrivate];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    if (!as || !scratch || !queue) return 1;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLAccelerationStructureCommandEncoder> build = [cb accelerationStructureCommandEncoder];
    if (!build) return 1;
    [build buildAccelerationStructure:as descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
    [build endEncoding];
    waitok(cb);

    NSString *source = @"#include <metal_stdlib>\n#include <metal_raytracing>\n"
        "using namespace metal; using namespace raytracing;\n"
        "float trace_one(primitive_acceleration_structure scene, uint i) {\n"
        " ray r; r.origin = float3((i & 1) ? 2.0f : 0.25f, 0.25f, 1.0f + float(i) / 32.0f);\n"
        " r.direction = float3(0,0,-1); r.min_distance = 0; r.max_distance = 10;\n"
        " intersector<triangle_data> query; auto hit = query.intersect(r, scene);\n"
        " return hit.type == intersection_type::triangle ? hit.distance : -1.0f; }\n"
        "kernel void trace(primitive_acceleration_structure scene [[buffer(0)]],"
        " device float *out [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i]=trace_one(scene,i); }\n"
        "vertex float4 vs_full(uint i [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0,1); }\n"
        "fragment float fs_trace(float4 p [[position]], primitive_acceleration_structure scene [[buffer(0)]]) { return trace_one(scene,uint(p.x)+16u*uint(p.y)); }\n"
        "struct V { float4 p [[position]]; float size [[point_size]]; float distance [[flat]]; };\n"
        "vertex V vs_trace(uint i [[vertex_id]], primitive_acceleration_structure scene [[buffer(0)]]) {\n"
        " V o; o.p=float4((float(i%16u)+0.5f)/8.0f-1.0f,1.0f-(float(i/16u)+0.5f)/2.0f,0,1);\n"
        " o.size=1.0f; o.distance=trace_one(scene,i); return o; }\n"
        "fragment float fs_distance(V i [[stage_in]]) { return i.distance; }\n";
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion3_0;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:options error:&error];
    id<MTLComputePipelineState> pipeline = library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"trace"] error:&error] : nil;
    if (!pipeline) {
        fprintf(stderr, "RESULT FAIL: ray-query pipeline: %s\n", error.description.UTF8String);
        return 1;
    }
    const unsigned n = 64;
    id<MTLBuffer> out = [dev newBufferWithLength:n*sizeof(float) options:MTLResourceStorageModeShared];
    if (!out) return 1;
    for (unsigned i = 0; i < n; ++i) ((float *)out.contents)[i] = NAN;
    cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    [compute setComputePipelineState:pipeline];
    [compute setAccelerationStructure:as atBufferIndex:0];
    [compute setBuffer:out offset:0 atIndex:1];
    [compute dispatchThreads:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [compute endEncoding];
    waitok(cb);
    unsigned wrong = 0;
    for (unsigned i = 0; i < n; ++i) {
        float expected = (i & 1) ? -1.0f : 1.0f + (float)i / 32.0f;
        float got = ((float *)out.contents)[i];
        if (!isfinite(got) || fabsf(got - expected) > 1e-5f) {
            fprintf(stderr, "ray %u: got %g expected %g\n", i, got, expected);
            ++wrong;
        }
    }
    printf("compute rayquery: 32 hits, 32 misses, %u/64 wrong\n", wrong);
    if (wrong) { puts("RESULT FAIL"); return 1; }
    if (!dev.supportsRaytracingFromRender) { puts("RESULT UNSUPPORTED: render ray queries"); return 2; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:16 height:4 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> pixels = [dev newBufferWithLength:256*4 options:MTLResourceStorageModeShared];
    if (!texture || !pixels) return 1;
    for (unsigned vertex = 0; vertex < 2; ++vertex) {
        const char *stage = vertex ? "vertex" : "fragment";
        printf("stage: %s rayquery\n", stage); fflush(stdout);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [library newFunctionWithName:vertex ? @"vs_trace" : @"vs_full"];
        pd.fragmentFunction = [library newFunctionWithName:vertex ? @"fs_distance" : @"fs_trace"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        if (vertex) pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
        id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!ps) { printf("RESULT FAIL: %s pipeline: %s\n",stage,error.description.UTF8String); return 1; }
        for (unsigned i=0; i<pixels.length/sizeof(float); ++i) ((float *)pixels.contents)[i] = NAN;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(-99,0,0,1);
        cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:rp];
        [render setRenderPipelineState:ps];
        if (vertex) [render setVertexAccelerationStructure:as atBufferIndex:0];
        else [render setFragmentAccelerationStructure:as atBufferIndex:0];
        [render drawPrimitives:vertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertex ? 64 : 3];
        [render endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(16,4,1)
                    toBuffer:pixels destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256*4];
        [blit endEncoding]; waitok(cb);
        wrong = 0;
        for (unsigned i=0; i<n; ++i) {
            float expected = (i & 1) ? -1.0f : 1.0f + (float)i / 32.0f;
            float got = *(float *)((uint8_t *)pixels.contents + (i/16)*256 + (i%16)*sizeof(float));
            if (!isfinite(got) || fabsf(got-expected)>1e-5f) {
                fprintf(stderr,"%s ray %u: got %g expected %g\n",stage,i,got,expected); ++wrong;
            }
        }
        printf("%s rayquery: 32 hits, 32 misses, %u/64 wrong\n",stage,wrong);
        if (wrong) { puts("RESULT FAIL"); return 1; }
    }
    puts("RESULT PASS: 192 checked compute, fragment and vertex ray queries"); return 0;
} }
