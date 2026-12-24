// upload_paths [rounds] [device name part]: every way bytes get from system memory into a texture, with random formats, sizes,
// origins, row pitches, buffer offsets, array slices and mip levels, several uploads in one command buffer. A CPU model of each
// texture must match its readback byte for byte. BAD=1 changes one byte of the model: the test must FAIL.
// clang -fobjc-arc -O2 -framework Metal -framework Foundation upload_paths.m -o upload_paths
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
static unsigned long long S = 88172645463325252ull; static unsigned rnd(unsigned n) { S ^= S << 13; S ^= S >> 7; S ^= S << 17; return (unsigned)(S >> 11) % n; }
int main(int ac, char **av) { @autoreleasepool {
    const int rounds = ac > 1 ? atoi(av[1]) : 60; NSString *want = @(ac > 2 ? av[2] : "MX250"); id<MTLDevice> D = nil; for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:want]) D = d;
    if (!D) { puts("no device"); return 2; } id<MTLCommandQueue> Q = [D newCommandQueue];
    static const struct { MTLPixelFormat f; unsigned bpb, blk; const char *n; } F[] = { { MTLPixelFormatR8Unorm, 1, 1, "R8" }, { MTLPixelFormatRG8Unorm, 2, 1, "RG8" }, { MTLPixelFormatBGRA8Unorm, 4, 1, "BGRA8" },
        { MTLPixelFormatRGBA16Uint, 8, 1, "RGBA16" }, { MTLPixelFormatRGBA32Uint, 16, 1, "RGBA32" }, { MTLPixelFormatBC1_RGBA, 8, 4, "BC1" }, { MTLPixelFormatBC7_RGBAUnorm, 16, 4, "BC7" } };
    unsigned long long bytes = 0; int bad = 0, uploads = 0;
    for (int r = 0; r < rounds && !bad; r++) @autoreleasepool {
        const int k = rnd(7); const unsigned b = F[k].bpb, g = F[k].blk, W = (rnd(r % 5 ? 700 : 2500) / g + 4) * g, H = (rnd(r % 5 ? 700 : 1500) / g + 4) * g, layers = 1 + rnd(3), mips = 1 + rnd(3);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:F[k].f width:W height:H mipmapped:NO]; td.textureType = MTLTextureType2DArray; td.arrayLength = layers; td.mipmapLevelCount = mips;
        td.usage = MTLTextureUsageShaderRead; td.storageMode = rnd(2) ? MTLStorageModePrivate : MTLStorageModeManaged; id<MTLTexture> t = [D newTextureWithDescriptor:td]; const BOOL cpu = td.storageMode == MTLStorageModeManaged;
        const unsigned sl = rnd(layers), lv = rnd(mips), w = MAX(1u, W >> lv), h = MAX(1u, H >> lv), cw = (w + g - 1) / g, ch = (h + g - 1) / g;
        NSMutableData *model = [NSMutableData dataWithLength:(size_t)cw * ch * b]; unsigned char *m = model.mutableBytes; id<MTLCommandBuffer> c = nil; NSMutableArray *keep = [NSMutableArray new];
        const int n = 1 + rnd(5); BOOL gpu = NO;   // replaceRegion only before any GPU work on the texture: Metal does not order them
        for (int u = 0; u < n; u++) {   // the first one covers the level
            const unsigned x = u ? rnd(cw) : 0, y = u ? rnd(ch) : 0, uw = u ? 1 + rnd(cw - x) : cw, uh = u ? 1 + rnd(ch - y) : ch, row = uw * b + rnd(9) * b, off = rnd(50) * 16; const size_t len = off + (size_t)row * uh;
            NSMutableData *src = [NSMutableData dataWithLength:len]; unsigned char *p = src.mutableBytes; for (size_t i = 0; i + 8 <= len; i += 8) { S ^= S << 13; S ^= S >> 7; S ^= S << 17; memcpy(p + i, &S, 8); }
            for (unsigned yy = 0; yy < uh; yy++) memcpy(m + ((size_t)(y + yy) * cw + x) * b, p + off + (size_t)yy * row, uw * b);
            const MTLOrigin o = MTLOriginMake(x * g, y * g, 0); const MTLSize sz = MTLSizeMake(MIN(uw * g, w - x * g), MIN(uh * g, h - y * g), 1); bytes += (size_t)row * uh; uploads++;
            if (cpu && !gpu && rnd(2)) { [t replaceRegion:(MTLRegion){ o, sz } mipmapLevel:lv slice:sl withBytes:p + off bytesPerRow:row bytesPerImage:(size_t)row * uh]; continue; }
            id<MTLBuffer> s = [D newBufferWithBytes:p length:len options:rnd(3) ? MTLResourceStorageModeShared : MTLResourceStorageModeManaged]; [keep addObject:s]; if (!c) c = [Q commandBuffer]; gpu = YES;
            id<MTLBlitCommandEncoder> e = [c blitCommandEncoder]; [e copyFromBuffer:s sourceOffset:off sourceBytesPerRow:row sourceBytesPerImage:(size_t)row * uh sourceSize:sz toTexture:t destinationSlice:sl destinationLevel:lv destinationOrigin:o]; [e endEncoding];
            if (rnd(4) == 0) { [c commit]; c = nil; }
        }
        if (c) [c commit];
        id<MTLBuffer> out = [D newBufferWithLength:model.length options:MTLResourceStorageModeShared]; id<MTLCommandBuffer> q = [Q commandBuffer]; id<MTLBlitCommandEncoder> e = [q blitCommandEncoder];
        [e copyFromTexture:t sourceSlice:sl sourceLevel:lv sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:cw * b destinationBytesPerImage:model.length]; [e endEncoding]; [q commit]; [q waitUntilCompleted];
        if (getenv("BAD") && r == rounds / 2) m[model.length / 2] ^= 1;
        if (q.error || memcmp(out.contents, m, model.length)) { const unsigned char *o = out.contents; size_t i = 0; while (i < model.length && o[i] == m[i]) i++; printf("round %d %s %ux%u slice %u level %u: wrong from byte %zu of %zu %s\n", r, F[k].n, W, H, sl, lv, i, model.length, q.error.description.UTF8String ?: ""); bad = 1; }
    }
    printf("%d uploads, %llu MB\n%s\n", uploads, bytes >> 20, bad ? "FAIL" : "PASS"); return bad;
} }
