// Build only on the workstation; execute only in an isolated NVMTL guest.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <uuid/uuid.h>

int main(void) { @autoreleasepool {
    id<MTLDevice> device=nil;
    for (id<MTLDevice> candidate in MTLCopyAllDevices()) {
        if ([NSStringFromClass([candidate class]) isEqualToString:@"NVMTLDevice"]) device=candidate;
    }
    if (!device) { puts("RESULT FAIL: no NVMTLDevice"); return 1; }
    printf("device: %s (%s)\n", device.name.UTF8String, NSStringFromClass([device class]).UTF8String);
    const NSUInteger words=16384, length=words*sizeof(uint32_t);
    id<MTLBuffer> source=[device newBufferWithLength:length options:MTLResourceStorageModeShared];
    id<MTLBuffer> result=[device newBufferWithLength:length options:MTLResourceStorageModeShared];
    id<MTLBuffer> managed=[device newBufferWithLength:length options:MTLResourceStorageModeManaged];
    id<MTLBuffer> direct=[device newBufferWithLength:length options:MTLResourceStorageModePrivate];
    MTLHeapDescriptor *descriptor=[MTLHeapDescriptor new];
    descriptor.storageMode=MTLStorageModePrivate;
    MTLSizeAndAlign requirement=[device heapBufferSizeAndAlignWithLength:length options:MTLResourceStorageModePrivate];
    descriptor.size=requirement.size;
    id<MTLHeap> heap=[device newHeapWithDescriptor:descriptor];
    id<MTLBuffer> placed=[heap newBufferWithLength:length options:MTLResourceStorageModePrivate];
    if (!source || !result || !managed || !direct || !heap || !placed ||
        !source.contents || !result.contents || !managed.contents ||
        source.storageMode!=MTLStorageModeShared || result.storageMode!=MTLStorageModeShared ||
        managed.storageMode!=MTLStorageModeManaged) {
        puts("RESULT FAIL: creation/shared/managed access"); return 1;
    }
    Dl_info image={0};
    IMP contentsMethod=class_getMethodImplementation([direct class],@selector(contents));
    if (!contentsMethod || !dladdr((void *)contentsMethod,&image) || !image.dli_fbase || !image.dli_fname) {
        puts("RESULT FAIL: contents implementation identity"); return 1;
    }
    const struct mach_header_64 *header=image.dli_fbase;
    if (header->magic!=MH_MAGIC_64) { puts("RESULT FAIL: contents image header"); return 1; }
    const uint8_t *position=(const uint8_t *)(header+1), *end=position+header->sizeofcmds;
    char imageUUID[37]={0};
    for (uint32_t n=0;n<header->ncmds;n++) {
        if ((size_t)(end-position)<sizeof(struct load_command)) break;
        const struct load_command *command=(const struct load_command *)position;
        if (command->cmdsize<sizeof(*command) || command->cmdsize>(size_t)(end-position)) break;
        if (command->cmd==LC_UUID && command->cmdsize>=sizeof(struct uuid_command))
            uuid_unparse_upper(((const struct uuid_command *)command)->uuid,imageUUID);
        position+=command->cmdsize;
    }
    if (!imageUUID[0]) { puts("RESULT FAIL: contents image UUID"); return 1; }
    printf("contents implementation: %s %s\n",imageUUID,image.dli_fname);
    for (NSUInteger i=0;i<words;i++) ((uint32_t *)source.contents)[i]=(uint32_t)i*22695477u+101u;
    id<MTLBuffer> initialized=[device newBufferWithBytes:source.contents length:length options:MTLResourceStorageModePrivate];
    if (!initialized || initialized.storageMode!=MTLStorageModePrivate) {
        puts("RESULT FAIL: initialized private buffer creation"); return 1;
    }
    printf("private CPU accessibility: direct=%d heap=%d initialized=%d\n",
           direct.contents!=NULL,placed.contents!=NULL,initialized.contents!=NULL);
    if (initialized.contents!=NULL) {
        puts("RESULT FAIL: initialized private buffer exposes CPU pointer"); return 1;
    }
    id<MTLCommandQueue> queue=[device newCommandQueue];
    if (!queue) { puts("RESULT FAIL: command queue"); return 1; }
    id<MTLCommandBuffer> initial=[queue commandBuffer];
    id<MTLBlitCommandEncoder> initialBlit=[initial blitCommandEncoder];
    if (!initial || !initialBlit) { puts("RESULT FAIL: initial private readback encoding"); return 1; }
    [initialBlit copyFromBuffer:initialized sourceOffset:0 toBuffer:result destinationOffset:0 size:length];
    [initialBlit endEncoding];
    dispatch_semaphore_t initialDone=dispatch_semaphore_create(0);
    __block atomic_uint initialCallbacks=0;
    [initial addCompletedHandler:^(id<MTLCommandBuffer> c) {
        (void)c; atomic_fetch_add(&initialCallbacks,1); dispatch_semaphore_signal(initialDone);
    }];
    [initial commit];
    if (dispatch_semaphore_wait(initialDone,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) ||
        initial.status!=MTLCommandBufferStatusCompleted || initial.error || atomic_load(&initialCallbacks)!=1) {
        puts("RESULT FAIL: initial private readback completion/10-second deadline"); return 1;
    }
    for (NSUInteger i=0;i<words;i++) {
        if (((uint32_t *)result.contents)[i]!=((uint32_t *)source.contents)[i]) {
            printf("RESULT FAIL: initialized private data index=%lu\n",(unsigned long)i); return 1;
        }
    }
    unsigned copies=0, checked=(unsigned)words;
    for (id<MTLBuffer> buffer in @[direct, placed, initialized]) {
        if (buffer.storageMode!=MTLStorageModePrivate || buffer.contents!=NULL) {
            puts("RESULT FAIL: private CPU access before GPU copy"); return 1;
        }
        for (unsigned round=0;round<2;round++) {
            uint32_t *input=source.contents, *output=result.contents;
            for (NSUInteger i=0;i<words;i++) { input[i]=(uint32_t)i*1664525u+round+copies*101u; output[i]=~input[i]; }
            id<MTLCommandBuffer> command=[queue commandBuffer];
            id<MTLBlitCommandEncoder> blit=[command blitCommandEncoder];
            if (!command || !blit) { puts("RESULT FAIL: command encoding"); return 1; }
            [blit copyFromBuffer:source sourceOffset:0 toBuffer:buffer destinationOffset:0 size:length];
            [blit copyFromBuffer:buffer sourceOffset:0 toBuffer:result destinationOffset:0 size:length];
            [blit endEncoding];
            dispatch_semaphore_t completed=dispatch_semaphore_create(0);
            __block atomic_uint callbacks=0;
            [command addCompletedHandler:^(id<MTLCommandBuffer> c) {
                (void)c; atomic_fetch_add(&callbacks,1); dispatch_semaphore_signal(completed);
            }];
            [command commit];
            if (dispatch_semaphore_wait(completed,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) ||
                command.status!=MTLCommandBufferStatusCompleted || command.error || atomic_load(&callbacks)!=1) {
                puts("RESULT FAIL: completion/error/10-second deadline"); return 1;
            }
            if (buffer.contents!=NULL || !source.contents || !result.contents) {
                puts("RESULT FAIL: contents changed accessibility"); return 1;
            }
            for (NSUInteger i=0;i<words;i++) {
                if (output[i]!=input[i]) { printf("RESULT FAIL: copy=%u index=%lu\n",copies,(unsigned long)i); return 1; }
                checked++;
            }
            copies++;
        }
    }
    printf("PASS private direct/heap/initialized contents NULL, shared/managed CPU pointers, initial private data preserved, %u completed roundtrips/%u exact words\n",copies,checked);
    puts("RESULT PASS");
    return 0;
} }
