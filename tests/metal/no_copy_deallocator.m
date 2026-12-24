// Build on the workstation; run only in the isolated NVMTL guest.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <stdint.h>

static int checkCase(id<MTLDevice> device, unsigned mode) {
    const size_t length=mode==0?65536:1048576, words=length/sizeof(uint32_t);
    void *pages=mmap(NULL,length,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
    if (pages==MAP_FAILED) return 1;
    for (size_t i=0;i<words;i++) ((uint32_t *)pages)[i]=(uint32_t)i*1664525u+mode*101u+17u;
    if (mode==2 && mprotect(pages,length,PROT_READ)) { munmap(pages,length);return 1; }
    __block atomic_uint callbacks=0;
    __block void *callbackBytes=NULL;
    __block NSUInteger callbackLength=0;
    dispatch_semaphore_t released=dispatch_semaphore_create(0);
    unsigned bad=0, checked=0;
    @autoreleasepool {
        MTLResourceOptions options=mode==1?MTLResourceStorageModeManaged:MTLResourceStorageModeShared;
        void (^deallocator)(void *,NSUInteger)=mode==3?nil:^(void *p,NSUInteger n) {
            callbackBytes=p;callbackLength=n;
            atomic_fetch_add(&callbacks,1);dispatch_semaphore_signal(released);
        };
        __attribute__((objc_precise_lifetime)) id<MTLBuffer> source=[device newBufferWithBytesNoCopy:pages length:length options:options deallocator:deallocator];
        id<MTLBuffer> output=[device newBufferWithLength:length options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue=[device newCommandQueue];
        if (!source || !output || !queue || source.length!=length || !source.contents || !output.contents ||
            source.storageMode!=(mode==1?MTLStorageModeManaged:MTLStorageModeShared)) bad++;
        if (!bad) {
            if (mode==1) [source didModifyRange:NSMakeRange(0,length)];
            id<MTLCommandBuffer> command=[queue commandBuffer];
            id<MTLBlitCommandEncoder> blit=[command blitCommandEncoder];
            if (!command || !blit) bad++;
            else {
                memset(output.contents,0,length);
                [blit copyFromBuffer:source sourceOffset:0 toBuffer:output destinationOffset:0 size:length];
                [blit endEncoding];
                dispatch_semaphore_t completed=dispatch_semaphore_create(0);
                __block atomic_uint completions=0;
                [command addCompletedHandler:^(id<MTLCommandBuffer> c) {
                    (void)c;atomic_fetch_add(&completions,1);dispatch_semaphore_signal(completed);
                }];
                [command commit];
                if (dispatch_semaphore_wait(completed,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) ||
                    command.status!=MTLCommandBufferStatusCompleted || command.error || atomic_load(&completions)!=1) bad++;
                if (!bad) for (size_t i=0;i<words;i++) {
                    if (((uint32_t *)output.contents)[i]!=((uint32_t *)pages)[i]) { bad++;break; }
                    checked++;
                }
            }
        }
        // The buffer is still strongly held, including after GPU completion.
        if (atomic_load(&callbacks)) bad++;
    }
    if (mode!=3) {
        if (dispatch_semaphore_wait(released,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) ||
            atomic_load(&callbacks)!=1 || callbackBytes!=pages || callbackLength!=length) bad++;
    } else if (atomic_load(&callbacks)) bad++;
    printf("case=%u bytes=%zu checked=%u callbacks=%u pointer-correct=%d callback-length=%lu bad=%u\n",
           mode,length,checked,atomic_load(&callbacks),callbackBytes==pages,(unsigned long)callbackLength,bad);
    fflush(stdout);
    // Never pass an untrusted callback address to munmap, including on the old driver.
    // If release did not arrive, keep the pages until process exit rather than race GPU use.
    if (!bad && (mode==3 || atomic_load(&callbacks))) munmap(pages,length);
    return bad!=0;
}

int main(void) { @autoreleasepool {
    id<MTLDevice> device=nil;
    for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([NSStringFromClass([d class]) isEqualToString:@"NVMTLDevice"]) device=d;
    if (!device) { puts("RESULT FAIL: no NVMTLDevice");return 1; }
    printf("device=%s class=%s\n",device.name.UTF8String,NSStringFromClass([device class]).UTF8String);
    unsigned bad=0;
    for (unsigned mode=0;mode<4;mode++) bad+=checkCase(device,mode);
    printf("RESULT %s: four no-copy lifetime cases, Shared/Managed/read-only/nil callback\n",bad?"FAIL":"PASS");
    return bad?1:0;
} }
