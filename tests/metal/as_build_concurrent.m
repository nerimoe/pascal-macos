// Independent BLAS/TLAS builds must not share descriptor conversion scratch.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>

static BOOL complete(id<MTLCommandBuffer> cb) {
    if (!cb) return NO;
    [cb commit]; [cb waitUntilCompleted];
    if (cb.status == MTLCommandBufferStatusCompleted) return YES;
    fprintf(stderr, "RESULT FAIL: command buffer: %s\n", cb.error.description.UTF8String);
    return NO;
}

static id<MTLAccelerationStructure> build(id<MTLDevice> d, id<MTLCommandQueue> q,
                                         MTLAccelerationStructureDescriptor *desc) {
    MTLAccelerationStructureSizes s = [d accelerationStructureSizesWithDescriptor:desc];
    if (!s.accelerationStructureSize || !s.buildScratchBufferSize ||
        s.accelerationStructureSize > 64*1024*1024 || s.buildScratchBufferSize > 64*1024*1024) return nil;
    id<MTLAccelerationStructure> as = [d newAccelerationStructureWithSize:s.accelerationStructureSize];
    id<MTLBuffer> scratch = [d newBufferWithLength:s.buildScratchBufferSize options:MTLResourceStorageModePrivate];
    if (!as || !scratch) return nil;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLAccelerationStructureCommandEncoder> enc = [cb accelerationStructureCommandEncoder];
    if (!enc) return nil;
    [enc buildAccelerationStructure:as descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
    [enc endEncoding];
    return complete(cb) ? as : nil;
}

static BOOL scene(id<MTLDevice> d, id<MTLCommandQueue> q, id<MTLComputePipelineState> p, unsigned worker) {
    const float z = 0.25f * worker;
    const float vertices[] = {0,0,z, 1,0,z, 0,1,z};
    id<MTLBuffer> vb = [d newBufferWithBytes:vertices length:sizeof(vertices) options:MTLResourceStorageModeShared];
    if (!vb) return NO;
    MTLAccelerationStructureTriangleGeometryDescriptor *tri = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    tri.vertexBuffer = vb; tri.vertexFormat = MTLAttributeFormatFloat3;
    tri.vertexStride = 12; tri.triangleCount = 1; tri.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor *bd = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    bd.geometryDescriptors = @[tri];
    id<MTLAccelerationStructure> blas = build(d, q, bd);
    if (!blas) return NO;
    MTLAccelerationStructureInstanceDescriptor instance = {0};
    instance.transformationMatrix.columns[0].x = 1;
    instance.transformationMatrix.columns[1].y = 1;
    instance.transformationMatrix.columns[2].z = 1;
    instance.transformationMatrix.columns[3].x = 4.0f * worker;
    instance.options = MTLAccelerationStructureInstanceOptionOpaque;
    instance.mask = 0xff;
    id<MTLBuffer> ib = [d newBufferWithBytes:&instance length:sizeof(instance) options:MTLResourceStorageModeShared];
    if (!ib) return NO;
    MTLInstanceAccelerationStructureDescriptor *td = [MTLInstanceAccelerationStructureDescriptor descriptor];
    td.instanceDescriptorBuffer = ib; td.instanceCount = 1;
    td.instanceDescriptorStride = sizeof(instance); td.instancedAccelerationStructures = @[blas];
    id<MTLAccelerationStructure> tlas = build(d, q, td);
    if (!tlas) return NO;
    id<MTLBuffer> out = [d newBufferWithLength:64*sizeof(float) options:MTLResourceStorageModeShared];
    if (!out) return NO;
    for (unsigned i=0; i<64; i++) ((float *)out.contents)[i] = NAN;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return NO;
    [enc setComputePipelineState:p]; [enc setAccelerationStructure:tlas atBufferIndex:0];
    [enc setBuffer:out offset:0 atIndex:1]; [enc setBytes:&worker length:sizeof(worker) atIndex:2];
    [enc dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [enc endEncoding];
    if (!complete(cb)) return NO;
    for (unsigned i=0; i<64; i++) {
        const float expected = (i&1) ? -1.0f : 10.0f + (float)i/32.0f - z;
        const float got = ((float *)out.contents)[i];
        if (!isfinite(got) || fabsf(got-expected)>1e-5f) {
            fprintf(stderr, "RESULT FAIL: worker %u ray %u: got %g expected %g\n", worker,i,got,expected);
            return NO;
        }
    }
    return YES;
}

int main(int argc, const char **argv) { @autoreleasepool {
    const BOOL serial = argc==2 && !strcmp(argv[1], "--serial");
    if (argc!=1 && !serial) return 2;
    id<MTLDevice> d = nil;
    for (id<MTLDevice> candidate in MTLCopyAllDevices())
        if ([candidate.name containsString:@"MX250"]) d = candidate;
    if (!d || !d.supportsRaytracing) { puts("RESULT FAIL: MX250 ray-query device missing"); return 1; }
    printf("device: %s; mode=%s\n", d.name.UTF8String, serial?"serial":"parallel"); fflush(stdout);
    NSString *source = @"#include <metal_stdlib>\n#include <metal_raytracing>\n"
        "using namespace metal; using namespace raytracing;\n"
        "kernel void trace(instance_acceleration_structure scene [[buffer(0)]],"
        " device float *out [[buffer(1)]], constant uint &worker [[buffer(2)]],"
        " uint i [[thread_position_in_grid]]) {\n"
        " ray r; r.origin = float3(4.0f*float(worker)+((i&1)?2.0f:0.25f), 0.25f, 10.0f+float(i)/32.0f);\n"
        " r.direction=float3(0,0,-1); r.min_distance=0; r.max_distance=20;\n"
        " intersector<triangle_data, instancing> query; auto hit=query.intersect(r,scene);\n"
        " out[i]=hit.type==intersection_type::triangle?hit.distance:-1.0f; }\n";
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new]; options.languageVersion = MTLLanguageVersion2_3;
    id<MTLLibrary> lib = [d newLibraryWithSource:source options:options error:&error];
    id<MTLComputePipelineState> p = lib ? [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"trace"] error:&error] : nil;
    if (!p) { fprintf(stderr,"RESULT FAIL: instance pipeline: %s\n",error.description.UTF8String); return 1; }
    if (serial) {
        id<MTLCommandQueue> q = [d newCommandQueue];
        if (!q) return 1;
        for (unsigned w=0; w<8; w++) { @autoreleasepool {
            if (!scene(d,q,p,w)) return 1;
        } }
        puts("AS builds: 8 scenes, 512 rays, 0 failures\nRESULT PASS"); return 0;
    }
    NSCondition *gate = [NSCondition new]; __block unsigned ready=0; __block BOOL go=NO;
    __block atomic_uint failed=0, done=0;
    dispatch_group_t group = dispatch_group_create();
    for (unsigned w=0; w<8; w++) dispatch_group_async(group,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{ @autoreleasepool {
        id<MTLCommandQueue> q = [d newCommandQueue];
        if (!q) atomic_fetch_add(&failed,1);
        [gate lock]; ++ready; [gate broadcast]; while (!go) [gate wait]; [gate unlock];
        for (unsigned round=0; round<8 && !atomic_load(&failed); round++) { @autoreleasepool {
            if (!scene(d,q,p,w)) { atomic_fetch_add(&failed,1); break; }
            atomic_fetch_add(&done,1);
        } }
    } });
    [gate lock]; while (ready!=8) [gate wait]; go=YES; [gate broadcast]; [gate unlock];
    dispatch_group_wait(group,DISPATCH_TIME_FOREVER);
    unsigned n=atomic_load(&done), bad=atomic_load(&failed);
    printf("AS builds: %u scenes, %u rays, %u failures\nRESULT %s\n",n,n*64,bad,n==64&&!bad?"PASS":"FAIL");
    return n!=64 || bad;
} }
