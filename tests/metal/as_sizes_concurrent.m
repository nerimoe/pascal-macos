#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>

static BOOL equal(MTLAccelerationStructureSizes a, MTLAccelerationStructureSizes b) {
    return a.accelerationStructureSize==b.accelerationStructureSize && a.buildScratchBufferSize==b.buildScratchBufferSize && a.refitScratchBufferSize==b.refitScratchBufferSize;
}
int main(void) { @autoreleasepool {
    id<MTLDevice> d=nil;
    for (id<MTLDevice> c in MTLCopyAllDevices()) if ([c.name containsString:@"NVIDIA"]) d=c;
    if (!d || !d.supportsRaytracing) { puts("RESULT FAIL: required ray-query device missing"); return 1; }
    printf("device: %s\n",d.name.UTF8String);
    NSMutableArray *descs=[NSMutableArray new];
    id<MTLBuffer> vb=[d newBufferWithLength:128*3*12 options:MTLResourceStorageModeShared];
    if (!vb) return 1;
    MTLAccelerationStructureSizes refs[8];
    for (unsigned t=0;t<8;t++) {
        MTLAccelerationStructureTriangleGeometryDescriptor *tri=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        tri.vertexBuffer=vb; tri.vertexFormat=MTLAttributeFormatFloat3; tri.vertexStride=12; tri.triangleCount=1u<<t; tri.opaque=YES;
        MTLPrimitiveAccelerationStructureDescriptor *desc=[MTLPrimitiveAccelerationStructureDescriptor descriptor];
        NSMutableArray *geoms=[NSMutableArray new]; for (unsigned g=0;g<32;g++) [geoms addObject:tri];
        desc.geometryDescriptors=geoms; [descs addObject:desc]; refs[t]=[d accelerationStructureSizesWithDescriptor:desc];
        if (!refs[t].accelerationStructureSize || !refs[t].buildScratchBufferSize) return 1;
        printf("reference %u: %lu %lu %lu\n",t,(unsigned long)refs[t].accelerationStructureSize,(unsigned long)refs[t].buildScratchBufferSize,(unsigned long)refs[t].refitScratchBufferSize);
    }
    if (equal(refs[0],refs[7])) { puts("RESULT FAIL: fixture sizes not distinct"); return 1; }
    NSCondition *gate=[NSCondition new]; __block unsigned ready=0; __block BOOL go=NO;
    __block atomic_uint wrong=0,done=0;
    MTLAccelerationStructureSizes *expected=refs;
    dispatch_group_t group=dispatch_group_create();
    for (unsigned t=0;t<8;t++) dispatch_group_async(group,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ @autoreleasepool {
        [gate lock]; ++ready; [gate broadcast]; while (!go) [gate wait]; [gate unlock];
        for (unsigned i=0;i<1000;i++) { @autoreleasepool {
            MTLAccelerationStructureSizes s=[d accelerationStructureSizesWithDescriptor:descs[t]];
            if (!equal(s,expected[t])) {
                if (atomic_fetch_add(&wrong,1)<8) printf("mismatch worker %u iteration %u: %lu %lu %lu\n",t,i,(unsigned long)s.accelerationStructureSize,(unsigned long)s.buildScratchBufferSize,(unsigned long)s.refitScratchBufferSize);
            }
            atomic_fetch_add(&done,1);
        } }
    } });
    [gate lock]; while (ready!=8) [gate wait]; go=YES; [gate broadcast]; [gate unlock];
    dispatch_group_wait(group,DISPATCH_TIME_FOREVER);
    printf("AS size queries: %u completed, %u mismatches\nRESULT %s\n",atomic_load(&done),atomic_load(&wrong),atomic_load(&wrong)?"FAIL":"PASS");
    return atomic_load(&wrong)!=0;
} }
