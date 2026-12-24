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

@interface NSObject (TiledTextureCopy)
- (id<MTLTexture>)newTiledTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)bpr;
@end

int main(void) { @autoreleasepool {
    setbuf(stdout,NULL);
    id<MTLDevice> device=nil;
    for (id<MTLDevice> d in MTLCopyAllDevices())
        if ([NSStringFromClass([d class]) isEqualToString:@"NVMTLDevice"]) device=d;
    if (!device) { puts("RESULT FAIL: no NVMTLDevice"); return 1; }
    printf("device: %s (%s)\n",device.name.UTF8String,NSStringFromClass([device class]).UTF8String);
    NSError *error=nil;
    NSString *msl=@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void read_tex(texture2d<uint,access::read> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.y*16+p.x]=t.read(p).x; }\n"
        "kernel void write_tex(texture2d<uint,access::write> t [[texture(0)]], constant uint &seed [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { t.write(uint4(seed+(p.y*16+p.x)*1664525u),p); }\n";
    id<MTLLibrary> library=[device newLibraryWithSource:msl options:nil error:&error];
    id<MTLComputePipelineState> read=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"read_tex"] error:&error]:nil;
    id<MTLComputePipelineState> write=library?[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"write_tex"] error:&error]:nil;
    id<MTLCommandQueue> queue=[device newCommandQueue];
    if (!read || !write || !queue) { printf("RESULT FAIL: pipeline/queue %s\n",error.description.UTF8String); return 1; }
    const NSUInteger width=16,height=4,count=64,bytes=256,pitch=68,length=1024;
    unsigned values=0,commands=0,rounds=0;
    for (unsigned mode=0;mode<2;mode++) for (unsigned shifted=0;shifted<2;shifted++) {
        const NSUInteger offset=shifted?256:0;
        id<MTLBuffer> backing=[device newBufferWithLength:length options:mode?MTLResourceStorageModeManaged:MTLResourceStorageModeShared];
        id<MTLBuffer> output=[device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
        if (!backing || !output || !backing.contents || !output.contents) { puts("RESULT FAIL: buffers"); return 1; }
        if (!rounds && !method_identity(backing,@selector(newTiledTextureWithDescriptor:offset:bytesPerRow:))) { puts("RESULT FAIL: actual fallback method identity"); return 1; }
        uint8_t *memory=backing.contents,original[1024];uint32_t expected[64],actual[64];
        memset(memory,0xa5,length);
        for (NSUInteger y=0;y<height;y++) for (NSUInteger x=0;x<width;x++) {
            uint32_t value=(uint32_t)((y*width+x)*22695477u+mode*71u+shifted*13u);
            memcpy(memory+offset+y*pitch+x*4,&value,4);expected[y*width+x]=value;
        }
        memcpy(original,memory,length);if(mode)[backing didModifyRange:NSMakeRange(0,length)];
        MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:width height:height mipmapped:NO];
        d.storageMode=MTLStorageModePrivate;d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        id<MTLTexture> texture=[(id)backing newTiledTextureWithDescriptor:d offset:offset bytesPerRow:pitch];
        // Pitch68 is rejected by the linear alias. A fallback is an independent CPU copy.
        if (!texture || texture.buffer || texture.storageMode!=MTLStorageModeShared || texture.textureType!=MTLTextureType2D ||
            texture.width!=width || texture.height!=height || d.storageMode!=MTLStorageModePrivate) { puts("RESULT FAIL: fallback creation/metadata"); return 1; }
        MTLRegion region=MTLRegionMake2D(0,0,width,height);memset(actual,0,sizeof actual);
        [texture getBytes:actual bytesPerRow:width*4 fromRegion:region mipmapLevel:0];
        if(memcmp(actual,expected,bytes)){puts("RESULT FAIL: initial CPU copy");return 1;}values+=count;
        id<MTLCommandBuffer> command=[queue commandBuffer];id<MTLComputeCommandEncoder> encoder=[command computeCommandEncoder];
        if(!encoder){puts("RESULT FAIL: GPU read encoding");return 1;}
        [encoder setComputePipelineState:read];[encoder setTexture:texture atIndex:0];[encoder setBuffer:output offset:0 atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,4,1)];[encoder endEncoding];
        if(!completed(command)||memcmp(output.contents,expected,bytes)){puts("RESULT FAIL: GPU read/10s completion");return 1;}values+=count;commands++;
        uint32_t seed=0x13579bdfu+rounds;
        command=[queue commandBuffer];encoder=[command computeCommandEncoder];if(!encoder){puts("RESULT FAIL: GPU write encoding");return 1;}
        [encoder setComputePipelineState:write];[encoder setTexture:texture atIndex:0];[encoder setBytes:&seed length:sizeof seed atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(8,4,1)];[encoder endEncoding];
        if(!completed(command)){puts("RESULT FAIL: GPU write/10s completion");return 1;}commands++;
        for(NSUInteger i=0;i<count;i++)expected[i]=seed+(uint32_t)i*1664525u;
        memset(actual,0,sizeof actual);[texture getBytes:actual bytesPerRow:width*4 fromRegion:region mipmapLevel:0];
        if(memcmp(actual,expected,bytes)||memcmp(memory,original,length)){puts("RESULT FAIL: final CPU read or original backing changed");return 1;}values+=count;rounds++;
        printf("PASS storage=%s offset=%lu pitch=68 CPU fallback, GPU read/write, original backing intact, 10s completion\n",mode?"Managed":"Shared",(unsigned long)offset);
    }
    printf("PASS four tiled-copy roundtrips, %u exact values, %u GPU commands/callbacks\n",values,commands);
    puts("RESULT PASS");return 0;
} }
