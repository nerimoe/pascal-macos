// Textures made over a buffer with row pitches the driver would not pick: compute read, compute write, render clear.
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
int main(void) { @autoreleasepool {
    id<MTLDevice> d = nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"NVIDIA"]) d = x;
    if (!d) { puts("no NVIDIA device"); return 2; }
    NSError *e = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void rd(texture2d<float> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {"
        " o[p.y * t.get_width() + p.x] = pack_float_to_unorm4x8(t.read(p)); }\n"
        "kernel void wr(texture2d<float, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) {"
        " t.write(unpack_unorm4x8_to_float(p.y * 65537u + p.x * 259u), p); }" options:nil error:&e];
    if (!lib) { puts(e.description.UTF8String); return 2; }
    id<MTLComputePipelineState> rd = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"rd"] error:&e];
    id<MTLComputePipelineState> wr = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"wr"] error:&e];
    id<MTLCommandQueue> q = [d newCommandQueue];
    struct { NSUInteger w, h, pitch; } c[] = { { 2448, 3264, 9984 }, { 2448, 3264, 9856 }, { 100, 60, 512 }, { 100, 60, 1280 }, { 33, 7, 256 }, { 64, 64, 4096 } };
    int bad = 0;
    for (unsigned i = 0; i < sizeof c / sizeof *c; i++) {
        NSUInteger w = c[i].w, h = c[i].h, row = c[i].pitch;
        id<MTLBuffer> b = [d newBufferWithLength:row * h options:MTLResourceStorageModeShared];
        id<MTLBuffer> o = [d newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
        uint32_t *s = b.contents, *r = o.contents;
        for (NSUInteger k = 0; k < row * h / 4; k++) s[k] = (uint32_t)(k * 2654435761u);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        id<MTLTexture> t = [b newTextureWithDescriptor:td offset:0 bytesPerRow:row];
        if (!t) { printf("FAIL %lux%lu pitch %lu: nil texture\n", w, h, row); bad++; continue; }
        NSUInteger wrong[3] = { 0 }, pad = 0;
        for (int pass = 0; pass < 2; pass++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:pass ? wr : rd]; [en setTexture:t atIndex:0]; [en setBuffer:o offset:0 atIndex:0];
            [en dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < row / 4; x++) {
                uint32_t v = s[y * row / 4 + x], init = (uint32_t)((y * row / 4 + x) * 2654435761u);
                if (x >= w) pad += v != init;
                else if (pass) wrong[1] += v != (uint32_t)(y * 65537u + x * 259u);
                else wrong[0] += r[y * w + x] != init;
            }
        }
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 1, 1);
        id<MTLCommandBuffer> cb = [q commandBuffer]; [[cb renderCommandEncoderWithDescriptor:rp] endEncoding]; [cb commit]; [cb waitUntilCompleted];
        for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < w; x++) wrong[2] += s[y * row / 4 + x] != 0xffff00ffu;
        int f = wrong[0] || wrong[1] || wrong[2] || pad; bad += f;
        printf("%s %lux%lu pitch %lu: read %lu write %lu clear %lu padding %lu wrong\n", f ? "FAIL" : "PASS", w, h, row, wrong[0], wrong[1], wrong[2], pad);
    }
    return bad != 0;
} }
