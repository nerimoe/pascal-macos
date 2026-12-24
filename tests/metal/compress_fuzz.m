// Lossless compression must be invisible: random clears, draws, uploads, copies and compute writes to a few render
// targets, with a CPU model of every pixel. Textures are thrown away and made anew all the time, so their memory is
// reused by images of another format or size. Every image is read back twice, by a copy and by a shader.
//   compress_fuzz [steps] [seed]     DEV=Iris picks another GPU; BAD=1 is the control and must FAIL
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
static uint32_t rs; static uint32_t rnd(uint32_t n) { rs ^= rs << 13; rs ^= rs >> 17; rs ^= rs << 5; return rs % n; }
static uint32_t pat(uint32_t x, uint32_t y, uint32_t c, uint32_t kind, uint32_t seed) {   // the same in the shader
    if (kind == 0) return seed * (c * 2 + 1);
    if (kind == 1) return seed + x * (c + 1) + (y >> 2) * 3;
    uint32_t h = (x * 374761393u + y * 668265263u + c * 2246822519u) ^ seed; h = (h ^ (h >> 13)) * 1274126177u; return h ^ (h >> 16); }
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;struct P{uint kind,seed,mask,x,y,w,h,ch;};"
"static uint pat(uint x,uint y,uint c,uint kind,uint seed){if(kind==0)return seed*(c*2+1);if(kind==1)return seed+x*(c+1)+(y>>2)*3;uint h=(x*374761393u+y*668265263u+c*2246822519u)^seed;h=(h^(h>>13))*1274126177u;return h^(h>>16);}"
"static uint4 px(uint2 q,constant P&p){return uint4(pat(q.x,q.y,0,p.kind,p.seed),pat(q.x,q.y,1,p.kind,p.seed),pat(q.x,q.y,2,p.kind,p.seed),pat(q.x,q.y,3,p.kind,p.seed))&p.mask;}"
"vertex float4 v(uint i[[vertex_id]]){return float4(i==1?3:-1,i==2?3:-1,.5,1);}"
"fragment uint4 f(float4 q[[position]],constant P&p[[buffer(0)]]){return px(uint2(q.xy),p);}"
"fragment float4 g(float4 q[[position]],constant P&p[[buffer(0)]]){return float4(px(uint2(q.xy),p))/255.;}"
"kernel void wu(texture2d<uint,access::write>t[[texture(0)]],constant P&p[[buffer(0)]],uint2 q[[thread_position_in_grid]]){if(q.x<p.w&&q.y<p.h){uint2 a=q+uint2(p.x,p.y);t.write(px(a,p),a);}}"
"kernel void wf(texture2d<float,access::write>t[[texture(0)]],constant P&p[[buffer(0)]],uint2 q[[thread_position_in_grid]]){if(q.x<p.w&&q.y<p.h){uint2 a=q+uint2(p.x,p.y);t.write(float4(px(a,p))/255.,a);}}"
"kernel void ru(texture2d<uint>t[[texture(0)]],device uint*o[[buffer(1)]],constant P&p[[buffer(0)]],uint2 q[[thread_position_in_grid]]){if(q.x<p.w&&q.y<p.h){uint4 c=t.read(q);for(uint k=0;k<p.ch;k++)o[(q.y*p.w+q.x)*p.ch+k]=c[k];}}"
"kernel void rf(texture2d<float>t[[texture(0)]],device uint*o[[buffer(1)]],constant P&p[[buffer(0)]],uint2 q[[thread_position_in_grid]]){if(q.x<p.w&&q.y<p.h){uint4 c=uint4(t.read(q)*255.+.5);for(uint k=0;k<p.ch;k++)o[(q.y*p.w+q.x)*p.ch+k]=c[k];}}";
typedef struct { uint32_t kind, seed, mask, x, y, w, h, ch; } P;
static const struct { MTLPixelFormat f; int ch, bits, unorm; const char *n; } F[] = { { MTLPixelFormatRGBA8Unorm, 4, 8, 1, "rgba8" }, { MTLPixelFormatR32Uint, 1, 32, 0, "r32u" }, { MTLPixelFormatRGBA8Uint, 4, 8, 0, "rgba8u" },
    { MTLPixelFormatRGBA16Uint, 4, 16, 0, "rgba16u" }, { MTLPixelFormatRG32Uint, 2, 32, 0, "rg32u" }, { MTLPixelFormatRGBA32Uint, 4, 32, 0, "rgba32u" }, { MTLPixelFormatR8Uint, 1, 8, 0, "r8u" } };
enum { NF = sizeof F / sizeof *F, NT = 6 };
typedef struct { __unsafe_unretained id<MTLTexture> t; uint32_t w, h, f; uint8_t *m; } T;
int main(int ac, char **av) { @autoreleasepool {
    const int steps = ac > 1 ? atoi(av[1]) : 300; rs = ac > 2 ? (uint32_t)atoi(av[2]) : 1; if (!rs) rs = 1; const char *want = getenv("DEV") ?: "MX250"; const int bad = getenv("BAD") != NULL;
    id<MTLDevice> D = nil; for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@(want)]) D = d; if (!D) { puts("no such GPU"); return 2; }
    NSError *e = nil; id<MTLLibrary> L = [D newLibraryWithSource:src options:nil error:&e]; if (!L) { NSLog(@"%@", e); return 2; } id<MTLCommandQueue> Q = [D newCommandQueue];
    id<MTLRenderPipelineState> rp[NF]; for (int i = 0; i < NF; i++) { MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [L newFunctionWithName:@"v"]; pd.fragmentFunction = [L newFunctionWithName:F[i].unorm ? @"g" : @"f"]; pd.colorAttachments[0].pixelFormat = F[i].f; rp[i] = [D newRenderPipelineStateWithDescriptor:pd error:&e]; if (!rp[i]) { NSLog(@"%@", e); return 2; } }
    id<MTLComputePipelineState> cs[4]; NSString *cn[] = { @"wu", @"wf", @"ru", @"rf" }; for (int i = 0; i < 4; i++) { cs[i] = [D newComputePipelineStateWithFunction:[L newFunctionWithName:cn[i]] error:&e]; if (!cs[i]) { NSLog(@"%@", e); return 2; } }
    static T t[NT]; id<MTLTexture> hold[NT]; long checked = 0, made = 0, wrong = 0; int ops[6] = { 0 };
    __strong id<MTLTexture> *H = hold; id<MTLCommandBuffer> c = [Q commandBuffer]; int pending = 0;
    for (int s = 0; s < steps && !wrong; s++) @autoreleasepool {
        const int k = (int)rnd(NT); T *a = &t[k]; if (!c) c = [Q commandBuffer];
        int fresh = 0; if (!a->t || rnd(12) == 0) { fresh = 1; a->f = rnd(NF); const int big = rnd(8) == 0; a->w = big ? 1300 + rnd(1400) : 16 + rnd(900); a->h = big ? 300 + rnd(1200) : 16 + rnd(700);
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:F[a->f].f width:a->w height:a->h mipmapped:NO]; d.storageMode = MTLStorageModePrivate; d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (rnd(2) ? MTLTextureUsageShaderWrite : 0);
            H[k] = [D newTextureWithDescriptor:d]; a->t = H[k]; if (!a->t) { puts("FAIL no texture"); return 1; } free(a->m); a->m = calloc((size_t)a->w * a->h, F[a->f].ch * F[a->f].bits / 8); made++; }
        const uint32_t ch = F[a->f].ch, by = F[a->f].bits / 8, px = ch * by, w = a->w, h = a->h; P p = { rnd(3), rnd(1u << 31) * 2 + 1, by == 4 ? ~0u : (1u << (8 * by)) - 1, 0, 0, w, h, ch };
        int op = fresh ? 0 : (int)rnd(5); if (op == 4 && !(a->t.usage & MTLTextureUsageShaderWrite)) op = 1;
        if (op) { p.x = rnd(w); p.y = rnd(h); p.w = 1 + rnd(w - p.x); p.h = 1 + rnd(h - p.y); if (rnd(4) == 0) { p.x = p.y = 0; p.w = w; p.h = h; } } ops[op]++;
#define EACH(X) for (uint32_t y = p.y; y < p.y + p.h; y++) for (uint32_t x = p.x; x < p.x + p.w; x++) for (uint32_t n = 0; n < ch; n++) { const uint32_t val_ = (X) & p.mask; memcpy(a->m + ((size_t)y * w + x) * px + n * by, &val_, by); }
        if (op == 0 || op == 1) { MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor new]; d.colorAttachments[0].texture = a->t; d.colorAttachments[0].storeAction = MTLStoreActionStore; d.colorAttachments[0].loadAction = op ? MTLLoadActionLoad : MTLLoadActionClear;
            if (!op) { p.kind = 0; static const uint32_t cc[] = { 0, 1, 255, 128, 77 }; uint32_t v = cc[rnd(5)]; if (v == 1 && getenv("DEV")) v = 3; /* Apple's AMD driver clears integer formats to 0 for 1 */ const double z = F[a->f].unorm ? v / 255. : v; d.colorAttachments[0].clearColor = MTLClearColorMake(z, z, z, z); EACH(v) }
            id<MTLRenderCommandEncoder> x = [c renderCommandEncoderWithDescriptor:d]; if (op) { [x setRenderPipelineState:rp[a->f]]; [x setScissorRect:(MTLScissorRect){ p.x, p.y, p.w, p.h }]; [x setFragmentBytes:&p length:sizeof p atIndex:0]; [x drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; EACH(pat(x, y, n, p.kind, p.seed)) } [x endEncoding]; }
        else if (op == 2) { EACH(pat(x, y, n, p.kind, p.seed)) const size_t rb = p.w * px; id<MTLBuffer> b = [D newBufferWithLength:rb * p.h options:MTLResourceStorageModeShared]; for (uint32_t y = 0; y < p.h; y++) memcpy((uint8_t *)b.contents + y * rb, a->m + ((size_t)(p.y + y) * w + p.x) * px, rb);
            id<MTLBlitCommandEncoder> x = [c blitCommandEncoder]; [x copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:rb sourceBytesPerImage:rb * p.h sourceSize:MTLSizeMake(p.w, p.h, 1) toTexture:a->t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(p.x, p.y, 0)]; [x endEncoding]; }
        else if (op == 3) { T *o = NULL; for (int i = 0; i < NT; i++) if (i != k && t[i].t && t[i].f == a->f) o = &t[i]; if (o) { p.w = MIN(p.w, o->w); p.h = MIN(p.h, o->h); const uint32_t sx = rnd(o->w - p.w + 1), sy = rnd(o->h - p.h + 1); id<MTLBlitCommandEncoder> x = [c blitCommandEncoder]; [x copyFromTexture:o->t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(sx, sy, 0) sourceSize:MTLSizeMake(p.w, p.h, 1) toTexture:a->t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(p.x, p.y, 0)]; [x endEncoding];
            for (uint32_t y = 0; y < p.h; y++) memcpy(a->m + ((size_t)(p.y + y) * w + p.x) * px, o->m + ((size_t)(sy + y) * o->w + sx) * px, p.w * px); } }
        else { id<MTLComputeCommandEncoder> x = [c computeCommandEncoder]; [x setComputePipelineState:cs[F[a->f].unorm]]; [x setTexture:a->t atIndex:0]; [x setBytes:&p length:sizeof p atIndex:0]; [x dispatchThreadgroups:MTLSizeMake((p.w + 7) / 8, (p.h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [x endEncoding]; EACH(pat(x, y, n, p.kind, p.seed)) }
        if (++pending < 6 && s != steps - 1) continue; pending = 0;
        id<MTLBuffer> bb[NT], sb[NT]; for (int i = 0; i < NT; i++) if (t[i].t) { const uint32_t cc = F[t[i].f].ch, pp = cc * F[t[i].f].bits / 8; const size_t n = (size_t)t[i].w * t[i].h; bb[i] = [D newBufferWithLength:n * pp options:MTLResourceStorageModeShared]; sb[i] = [D newBufferWithLength:n * cc * 4 options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> x = [c blitCommandEncoder]; [x copyFromTexture:t[i].t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t[i].w, t[i].h, 1) toBuffer:bb[i] destinationOffset:0 destinationBytesPerRow:t[i].w * pp destinationBytesPerImage:n * pp]; [x endEncoding];
            P q = { 0, 0, 0, 0, 0, t[i].w, t[i].h, cc }; id<MTLComputeCommandEncoder> y = [c computeCommandEncoder]; [y setComputePipelineState:cs[2 + F[t[i].f].unorm]]; [y setTexture:t[i].t atIndex:0]; [y setBytes:&q length:sizeof q atIndex:0]; [y setBuffer:sb[i] offset:0 atIndex:1]; [y dispatchThreadgroups:MTLSizeMake((q.w + 7) / 8, (q.h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [y endEncoding]; }
        [c commit]; [c waitUntilCompleted]; if (c.error) { printf("FAIL step %d: %s\n", s, c.error.description.UTF8String); return 1; } c = nil;
        if (bad && s > steps / 2) t[k].m[((size_t)t[k].h / 2 * t[k].w + t[k].w / 2) * F[t[k].f].ch * F[t[k].f].bits / 8] ^= 1;
        for (int i = 0; i < NT; i++) if (t[i].t) { const uint32_t cc = F[t[i].f].ch, bz = F[t[i].f].bits / 8, pp = cc * bz; const uint8_t *m = t[i].m, *g = bb[i].contents; const uint32_t *r = sb[i].contents; const size_t n = (size_t)t[i].w * t[i].h; long d1 = 0, d2 = 0; size_t at = 0;
            for (size_t j = 0; j < n; j++) { if (memcmp(m + j * pp, g + j * pp, pp)) { if (!d1 && !d2) at = j; d1++; } int o = 0; for (uint32_t q = 0; q < cc; q++) { uint32_t v = 0; memcpy(&v, m + j * pp + q * bz, bz); o |= v != r[j * cc + q]; } if (o) { if (!d1 && !d2) at = j; d2++; } }
            checked += (long)n; if (d1 || d2) { uint32_t w0 = 0, g0 = 0; memcpy(&w0, m + at * pp, bz); memcpy(&g0, g + at * pp, bz); wrong += d1 + d2; printf("step %d: %s %ux%u texture %d: %ld pixels wrong by copy, %ld by shader, first at (%zu,%zu): want %x, copied %x, read %x\n", s, F[t[i].f].n, t[i].w, t[i].h, i, d1, d2, at % t[i].w, at / t[i].w, w0, g0, r[at * cc]); } }
    }
    printf("%s on %s: %d steps (%d clears, %d draws, %d uploads, %d copies, %d compute), %ld textures, %.0f Mpixel compared twice, %ld wrong\n", wrong ? "FAIL" : "PASS", D.name.UTF8String, steps, ops[0], ops[1], ops[2], ops[3], ops[4], made, checked / 1e6, wrong);
    return wrong != 0;
} }
