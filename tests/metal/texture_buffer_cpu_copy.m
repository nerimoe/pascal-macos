// Build on the workstation. Run only in the isolated NVMTL guest.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <uuid/uuid.h>

static BOOL completed(id<MTLCommandBuffer> command) {
    if (!command) return NO;
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block atomic_uint callbacks=0;
    [command addCompletedHandler:^(id<MTLCommandBuffer> c) {
        (void)c; atomic_fetch_add(&callbacks,1); dispatch_semaphore_signal(done);
    }];
    [command commit];
    return !dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)) &&
        command.status==MTLCommandBufferStatusCompleted && !command.error && atomic_load(&callbacks)==1;
}

static BOOL method_identity(id object, SEL selector) {
    Dl_info info={0}; IMP implementation=class_getMethodImplementation([object class],selector);
    if (!implementation || !dladdr((void *)implementation,&info) || !info.dli_fbase || !info.dli_fname) return NO;
    const struct mach_header_64 *header=info.dli_fbase;
    if (header->magic!=MH_MAGIC_64) return NO;
    const uint8_t *p=(const uint8_t *)(header+1), *end=p+header->sizeofcmds;
    for (uint32_t n=0;n<header->ncmds;n++) {
        if ((size_t)(end-p)<sizeof(struct load_command)) return NO;
        const struct load_command *command=(const struct load_command *)p;
        if (command->cmdsize<sizeof(*command) || command->cmdsize>(size_t)(end-p)) return NO;
        if (command->cmd==LC_UUID && command->cmdsize>=sizeof(struct uuid_command)) {
            char uuid[37]; uuid_unparse_upper(((const struct uuid_command *)command)->uuid,uuid);
            printf("method implementation: %s %s %s\n",sel_getName(selector),uuid,info.dli_fname); return YES;
        }
        p+=command->cmdsize;
    }
    return NO;
}

int main(void) { @autoreleasepool {
    setbuf(stdout,NULL);
    id<MTLDevice> device=nil;
    for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([NSStringFromClass([d class]) isEqualToString:@"NVMTLDevice"]) device=d;
    if (!device) { puts("RESULT FAIL: no NVMTLDevice"); return 1; }
    printf("device: %s (%s)\n",device.name.UTF8String,NSStringFromClass([device class]).UTF8String);
    NSError *error=nil;
    NSString *msl=@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void read_tex(texture_buffer<uint,access::read> t [[texture(0)]], device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i]=t.read(i).x; }\n"
        "kernel void write_tex(texture_buffer<uint,access::write> t [[texture(0)]], constant uint &seed [[buffer(0)]], uint i [[thread_position_in_grid]]) { t.write(uint4(seed+i*1664525u),i); }\n";
    id<MTLLibrary> library=[device newLibraryWithSource:msl options:nil error:&error];
    id<MTLComputePipelineState> read=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"read_tex"] error:&error]:nil;
    id<MTLComputePipelineState> write=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"write_tex"] error:&error]:nil;
    id<MTLCommandQueue> queue=[device newCommandQueue];
    if (!read || !write || !queue) { printf("RESULT FAIL: pipeline/queue %s\n",error.description.UTF8String); return 1; }
    const NSUInteger count=64, bytes=count*sizeof(uint32_t);
    NSUInteger alignment=[device minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatR32Uint];
    if (!alignment || alignment>4096) { puts("RESULT FAIL: unexpected alignment"); return 1; }
    const NSUInteger offset=((256+alignment-1)/alignment)*alignment, length=offset+bytes+256;
    unsigned values=0, commands=0, rounds=0;
    for (unsigned mode=0;mode<2;mode++) for (unsigned compact=0;compact<2;compact++) {
        const MTLResourceOptions options=mode?MTLResourceStorageModeManaged:MTLResourceStorageModeShared;
        id<MTLBuffer> backing=[device newBufferWithLength:length options:options];
        id<MTLBuffer> output=[device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *d=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:count resourceOptions:options usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
        id<MTLTexture> texture=[backing newTextureWithDescriptor:d offset:offset bytesPerRow:bytes];
        if (!backing || !output || !texture || !backing.contents || !output.contents ||
            texture.textureType!=MTLTextureTypeTextureBuffer || texture.width!=count || texture.bufferOffset!=offset ||
            texture.storageMode!=(mode?MTLStorageModeManaged:MTLStorageModeShared)) {
            puts("RESULT FAIL: buffer/texture creation or metadata"); return 1;
        }
        if (!rounds && (!method_identity(texture,@selector(getBytes:bytesPerRow:fromRegion:mipmapLevel:)) ||
                       !method_identity(texture,@selector(replaceRegion:mipmapLevel:withBytes:bytesPerRow:)))) {
            puts("RESULT FAIL: actual CPU-copy method identity"); return 1;
        }
        uint8_t *memory=backing.contents; memset(memory,0xa5,length);
        if (mode) [backing didModifyRange:NSMakeRange(0,length)];
        uint32_t input[64], expected[64], actual[64];
        for (NSUInteger i=0;i<count;i++) input[i]=expected[i]=(uint32_t)(i*22695477u+mode*71u+compact*13u);
        MTLRegion full=MTLRegionMake1D(0,count), part=MTLRegionMake1D(7,19);
        if (compact) [texture replaceRegion:full mipmapLevel:0 withBytes:input bytesPerRow:0];
        else [texture replaceRegion:full mipmapLevel:0 slice:0 withBytes:input bytesPerRow:0 bytesPerImage:0];
        for (NSUInteger i=0;i<19;i++) input[i]=expected[7+i]=0xabcdef00u+(uint32_t)i;
        if (compact) [texture replaceRegion:part mipmapLevel:0 withBytes:input bytesPerRow:0];
        else [texture replaceRegion:part mipmapLevel:0 slice:0 withBytes:input bytesPerRow:0 bytesPerImage:0];
        // Check valid CPU API behavior before submitting GPU work.
        if (memcmp(memory+offset,expected,bytes)) {
            printf("RESULT FAIL: CPU texture-buffer write mode=%u compact=%u\n",mode,compact); return 1;
        }
        for (NSUInteger i=0;i<length;i++) if ((i<offset || i>=offset+bytes) && memory[i]!=0xa5) {
            puts("RESULT FAIL: CPU write changed backing guards"); return 1;
        }
        memset(actual,0,sizeof actual);
        if (compact) [texture getBytes:actual bytesPerRow:0 fromRegion:full mipmapLevel:0];
        else [texture getBytes:actual bytesPerRow:0 bytesPerImage:0 fromRegion:full mipmapLevel:0 slice:0];
        if (memcmp(actual,expected,bytes)) { puts("RESULT FAIL: CPU texture-buffer read"); return 1; }
        values+=count;
        id<MTLCommandBuffer> command=[queue commandBuffer]; id<MTLComputeCommandEncoder> encoder=[command computeCommandEncoder];
        if (!encoder) { puts("RESULT FAIL: GPU read encoding"); return 1; }
        [encoder setComputePipelineState:read];[encoder setTexture:texture atIndex:0];[encoder setBuffer:output offset:0 atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];[encoder endEncoding];
        if (!completed(command) || memcmp(output.contents,expected,bytes)) { puts("RESULT FAIL: GPU observed CPU texture-buffer write/10s completion"); return 1; }
        values+=count;commands++;
        uint32_t seed=0x13579bdfu+rounds;
        command=[queue commandBuffer];encoder=[command computeCommandEncoder];
        if (!encoder) { puts("RESULT FAIL: GPU write encoding"); return 1; }
        [encoder setComputePipelineState:write];[encoder setTexture:texture atIndex:0];[encoder setBytes:&seed length:sizeof seed atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];[encoder endEncoding];
        if (mode) {
            id<MTLBlitCommandEncoder> blit=[command blitCommandEncoder];
            if (!blit) { puts("RESULT FAIL: managed synchronization encoding"); return 1; }
            [blit synchronizeResource:backing];[blit endEncoding];
        }
        if (!completed(command)) { puts("RESULT FAIL: GPU write/10s completion"); return 1; }
        for (NSUInteger i=0;i<count;i++) expected[i]=seed+(uint32_t)i*1664525u;
        memset(actual,0,sizeof actual);
        if (compact) [texture getBytes:actual bytesPerRow:0 fromRegion:full mipmapLevel:0];
        else [texture getBytes:actual bytesPerRow:0 bytesPerImage:0 fromRegion:full mipmapLevel:0 slice:0];
        if (memcmp(actual,expected,bytes)) { puts("RESULT FAIL: CPU texture-buffer read after GPU write"); return 1; }
        values+=count;commands++;rounds++;
        printf("PASS storage=%s compact=%u CPU partial write/read, GPU read/write, 10s completion\n",mode?"Managed":"Shared",compact);
    }
    printf("PASS four texture-buffer roundtrips, %u exact values, %u GPU commands/callbacks\n",values,commands);
    puts("RESULT PASS");return 0;
} }
