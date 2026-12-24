#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); return 1; } } while (0)

int main(void) { @autoreleasepool {
    id<MTLDevice> device = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"MX250"]) device = d;
    CHECK(device);
    MTLHeapDescriptor *descriptor = [MTLHeapDescriptor new];
    descriptor.size = 1048576;
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.type = MTLHeapTypeSparse;
    id<MTLHeap> unsupported = [device newHeapWithDescriptor:descriptor];
    if (unsupported) {
        fprintf(stderr, "REPRODUCED: unsupported sparse heap was accepted (type=%lu)\n", (unsigned long)unsupported.type);
        return 1;
    }
    const NSUInteger count = 65536, bytes = count * sizeof(uint32_t);
    id<MTLBuffer> input = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    CHECK(input && input.contents && output && output.contents && queue);
    for (NSUInteger i = 0; i < count; ++i) ((uint32_t *)input.contents)[i] = (uint32_t)i * 1664525u + 1013904223u;
    unsigned checked = 0;
    for (unsigned placement = 0; placement < 2; ++placement) {
        for (unsigned shared = 0; shared < 2; ++shared) { @autoreleasepool {
            descriptor.type = placement ? MTLHeapTypePlacement : MTLHeapTypeAutomatic;
            descriptor.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
            MTLResourceOptions options = shared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate;
            MTLSizeAndAlign requirements = [device heapBufferSizeAndAlignWithLength:bytes options:options];
            CHECK(requirements.size >= bytes && requirements.align);
            descriptor.size = requirements.size + 65536;
            id<MTLHeap> heap = [device newHeapWithDescriptor:descriptor];
            CHECK(heap && heap.type == descriptor.type && heap.storageMode == descriptor.storageMode);
            id<MTLBuffer> buffer = placement ? [heap newBufferWithLength:bytes options:options offset:0]
                                           : [heap newBufferWithLength:bytes options:options];
            CHECK(buffer && buffer.heap == heap && buffer.length == bytes);
            CHECK(shared ? buffer.contents != NULL : buffer.contents == NULL);
            memset(output.contents, 0, bytes);
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            CHECK(command && blit);
            [blit copyFromBuffer:input sourceOffset:0 toBuffer:buffer destinationOffset:0 size:bytes];
            [blit copyFromBuffer:buffer sourceOffset:0 toBuffer:output destinationOffset:0 size:bytes];
            [blit endEncoding]; [command commit]; [command waitUntilCompleted];
            CHECK(command.status == MTLCommandBufferStatusCompleted && !command.error);
            for (NSUInteger i = 0; i < count; ++i) CHECK(((uint32_t *)output.contents)[i] == ((uint32_t *)input.contents)[i]);
            checked += (unsigned)count;
            printf("PASS: %s %s heap, %lu values\n", placement ? "placement" : "automatic", shared ? "Shared" : "Private", (unsigned long)count);
        } }
    }
    printf("RESULT PASS: unsupported sparse rejected; four heap modes, %u values correct\n", checked);
    return 0;
} }
