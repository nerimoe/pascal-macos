// Exact point conversion, views and GPU writes; filtered hashes must match before/after.
// clang -fobjc-arc -O2 srgb_precision.m -framework Foundation -framework Metal -o srgb_precision
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static id<MTLSamplerState> nearest;
static unsigned failures;
enum { W = 256, H = 2, OPS = 6 };

static double decode(double x) { return x <= .04045 ? x/12.92 : pow((x+.055)/1.055, 2.4); }
static void require(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "%s\n", message.UTF8String); exit(2); }
}
static void waitcb(id<MTLCommandBuffer> cb) {
    [cb commit]; [cb waitUntilCompleted]; require(!cb.error, cb.error.description);
}
static void fill(uint8_t *bytes, unsigned width, unsigned height, unsigned seed, BOOL bgra) {
    for (unsigned y = 0; y < height; y++) for (unsigned x = 0; x < width; x++) {
        uint8_t rgba[4] = { x+seed+17*y, 255-x+seed+3*y, 37*x+13+seed+5*y, 73*x+5+seed+7*y };
        for (unsigned c = 0; c < 4; c++) bytes[4*(y*width+x)+c] = rgba[bgra && c < 3 ? 2-c : c];
    }
}

static void check(NSString *label, id<MTLTexture> texture, const uint8_t *bytes,
                  BOOL bgra, BOOL srgb, BOOL swizzle, BOOL argument_buffer) {
    NSError *error = nil;
    id<MTLFunction> f = [library newFunctionWithName:argument_buffer ? @"ka" : @"k"];
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:f error:&error];
    require(pipeline != nil, error.description);
    unsigned width = (unsigned)texture.width, height = (unsigned)texture.height;
    unsigned ops = argument_buffer ? 3 : OPS;
    size_t count = width*height;
    id<MTLBuffer> output = [device newBufferWithLength:count*OPS*16 options:MTLResourceStorageModeShared];
    require(output != nil, @"output allocation failed");
    memset(output.contents, 0xee, output.length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    if (argument_buffer) {
        id<MTLArgumentEncoder> ae = [f newArgumentEncoderWithBufferIndex:0];
        id<MTLBuffer> arguments = [device newBufferWithLength:ae.encodedLength options:MTLResourceStorageModeShared];
        require(ae != nil && arguments != nil, @"argument buffer allocation failed");
        [ae setArgumentBuffer:arguments offset:0]; [ae setTexture:texture atIndex:0];
        [e setBuffer:arguments offset:0 atIndex:0]; [e setBuffer:output offset:0 atIndex:1];
        [e useResource:texture usage:MTLResourceUsageRead];
    } else {
        [e setTexture:texture atIndex:0]; [e setBuffer:output offset:0 atIndex:0];
    }
    [e setSamplerState:nearest atIndex:0];
    [e dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [e endEncoding]; waitcb(cb);
    const float *out = output.contents;
    unsigned bad = 0; double maxerr = 0;
    for (unsigned i = 0; i < count; i++) {
        double expected[4], v[4];
        for (unsigned c = 0; c < 4; c++) {
            v[c] = bytes[4*i+(bgra && c < 3 ? 2-c : c)]/255.0;
            if (srgb && c < 3) v[c] = decode(v[c]);
        }
        if (swizzle) { expected[0]=v[3]; expected[1]=v[0]; expected[2]=1; expected[3]=v[2]; }
        else memcpy(expected, v, sizeof v);
        for (unsigned op = 0; op < 3; op++) for (unsigned c = 0; c < 4; c++) {
            double got = out[(i*ops+op)*4+c], err = fabs(got-expected[c]);
            maxerr = fmax(maxerr, err);
            if (!isfinite(got) || err > 1e-6) {
                if (bad < 2) printf("MISMATCH %s texel=%u op=%u ch=%u expected=%.9g got=%.9g\n",
                                   label.UTF8String, i, op, c, expected[c], got);
                bad++;
            }
        }
    }
    printf("POINT %s values=%zu bad=%u max_error=%.9g\n", label.UTF8String, count*3*4, bad, maxerr);
    if (bad) failures++;
    // Keep these hashes: decoding an already-filtered UNORM value changes them.
    for (unsigned op = 3; op < ops; op++) {
        uint64_t hash = UINT64_C(14695981039346656037);
        for (unsigned i = 0; i < count; i++) for (unsigned c = 0; c < 4; c++) {
            float v = out[(i*ops+op)*4+c]; uint32_t bits; memcpy(&bits, &v, 4);
            require(isfinite(v) && v >= -.001f && v <= 1.001f, @"invalid filtered sample");
            for (unsigned b = 0; b < 4; b++) { hash ^= (bits >> (8*b)) & 255; hash *= UINT64_C(1099511628211); }
        }
        printf("FILTER %s mode=%u hash=%016llx\n", label.UTF8String, op, (unsigned long long)hash);
    }
}

int main(void) { @autoreleasepool {
    for (id<MTLDevice> candidate in MTLCopyAllDevices())
        if ([candidate.name containsString:@"MX250"]) device = candidate;
    require(device != nil, @"MX250 absent");
    queue = [device newCommandQueue]; printf("device=%s\n", device.name.UTF8String);
    NSError *error = nil;
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void k(texture2d<float> t [[texture(0)]], device float4* o [[buffer(0)]], sampler sn [[sampler(0)]], uint2 p [[thread_position_in_grid]]) {"
    "uint i=p.y*t.get_width()+p.x; float2 uv=(float2(p)+0.5)/float2(t.get_width(),t.get_height());"
    "constexpr sampler point(coord::pixel,filter::nearest,address::clamp_to_edge);"
    "constexpr sampler bilinear(coord::normalized,filter::linear,address::clamp_to_edge);"
    "constexpr sampler trilinear(coord::normalized,min_filter::linear,mag_filter::linear,mip_filter::linear,address::clamp_to_edge);"
    "constexpr sampler aniso(coord::normalized,filter::linear,mip_filter::linear,max_anisotropy(4),address::clamp_to_edge);"
    "o[6*i]=t.read(p); o[6*i+1]=t.sample(point,float2(p)+0.5,level(0)); o[6*i+2]=t.sample(sn,uv,level(0));"
    "o[6*i+3]=t.sample(bilinear,uv+float2(0.375/t.get_width(),0),level(0));"
    "o[6*i+4]=t.sample(trilinear,uv,level(0.5));"
    "o[6*i+5]=t.sample(aniso,uv,gradient2d(float2(4.0/t.get_width(),0),float2(0,1.0/t.get_height()))); }"
    "struct Args {texture2d<float> t [[id(0)]];};"
    "kernel void ka(constant Args& a [[buffer(0)]], device float4* o [[buffer(1)]], sampler sn [[sampler(0)]], uint2 p [[thread_position_in_grid]]) {"
    "uint i=p.y*a.t.get_width()+p.x;float2 uv=(float2(p)+0.5)/float2(a.t.get_width(),a.t.get_height());"
    "constexpr sampler point(coord::pixel,filter::nearest,address::clamp_to_edge);"
    "o[3*i]=a.t.read(p);o[3*i+1]=a.t.sample(point,float2(p)+0.5,level(0));o[3*i+2]=a.t.sample(sn,uv,level(0));}";
    library = [device newLibraryWithSource:source options:nil error:&error]; require(library != nil, error.description);
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterNearest; sd.mipFilter=MTLSamplerMipFilterNearest;
    sd.sAddressMode=sd.tAddressMode=MTLSamplerAddressModeClampToEdge;
    nearest=[device newSamplerStateWithDescriptor:sd]; require(nearest != nil, @"sampler allocation failed");
    for (unsigned order = 0; order < 2; order++) {
        BOOL bgra = order != 0;
        MTLPixelFormat sf = bgra ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm_sRGB;
        MTLPixelFormat uf = bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
        NSString *name = bgra ? @"bgra" : @"rgba";
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sf width:W height:H mipmapped:YES];
        td.storageMode=MTLStorageModeManaged; td.usage=MTLTextureUsageShaderRead|MTLTextureUsagePixelFormatView;
        id<MTLTexture> texture=[device newTextureWithDescriptor:td]; require(texture != nil, @"texture allocation failed");
        uint8_t bytes[W*H*4], mip[W/2*4]; fill(bytes,W,H,0,bgra); fill(mip,W/2,1,53,bgra);
        [texture replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:bytes bytesPerRow:W*4];
        [texture replaceRegion:MTLRegionMake2D(0,0,W/2,1) mipmapLevel:1 withBytes:mip bytesPerRow:W/2*4];
        // Initialize every mip touched by anisotropic LOD selection.
        for (unsigned level=2; level<texture.mipmapLevelCount; level++) {
            unsigned width=MAX(1,W>>level); uint8_t data[W*4]; fill(data,width,1,53+level,bgra);
            [texture replaceRegion:MTLRegionMake2D(0,0,width,1) mipmapLevel:level withBytes:data bytesPerRow:width*4];
        }
        check([name stringByAppendingString:@"-base"],texture,bytes,bgra,YES,NO,NO);
        check([name stringByAppendingString:@"-argbuf"],texture,bytes,bgra,YES,NO,YES);
        id<MTLTexture> raw=[texture newTextureViewWithPixelFormat:uf]; require(raw != nil,@"UNORM view refused");
        check([name stringByAppendingString:@"-unorm"],raw,bytes,bgra,NO,NO,NO);
        id<MTLTexture> back=[raw newTextureViewWithPixelFormat:sf]; require(back != nil,@"sRGB view refused");
        check([name stringByAppendingString:@"-view-back"],back,bytes,bgra,YES,NO,NO);
        id<MTLTexture> mipview=[texture newTextureViewWithPixelFormat:sf textureType:MTLTextureType2D levels:NSMakeRange(1,1) slices:NSMakeRange(0,1)];
        require(mipview != nil,@"mip view refused");
        check([name stringByAppendingString:@"-mip"],mipview,mip,bgra,YES,NO,NO);
        MTLTextureSwizzleChannels swz=MTLTextureSwizzleChannelsMake(MTLTextureSwizzleAlpha,MTLTextureSwizzleRed,MTLTextureSwizzleOne,MTLTextureSwizzleBlue);
        id<MTLTexture> swizzled=[texture newTextureViewWithPixelFormat:sf textureType:MTLTextureType2D levels:NSMakeRange(0,texture.mipmapLevelCount) slices:NSMakeRange(0,1) swizzle:swz];
        require(swizzled != nil,@"swizzled view refused");
        check([name stringByAppendingString:@"-swizzle"],swizzled,bytes,bgra,YES,YES,NO);
        // A raw GPU copy must become visible through the existing linear aliases.
        id<MTLTexture> upload=[device newTextureWithDescriptor:td]; require(upload != nil,@"upload texture allocation failed");
        fill(bytes,W,H,91,bgra);
        [upload replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:bytes bytesPerRow:W*4];
        id<MTLCommandBuffer> cb=[queue commandBuffer]; id<MTLBlitCommandEncoder> blit=[cb blitCommandEncoder];
        [blit copyFromTexture:upload sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(W,H,1)
                   toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [blit endEncoding]; waitcb(cb);
        check([name stringByAppendingString:@"-gpu-copy"],texture,bytes,bgra,YES,NO,NO);
        check([name stringByAppendingString:@"-gpu-copy-view"],swizzled,bytes,bgra,YES,YES,NO);
    }
    printf("RESULT %s: %u point-conversion cases failed; filtered paths recorded separately\n", failures?"FAIL":"PASS", failures);
    return failures ? 1 : 0;
}}
