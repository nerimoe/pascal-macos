// A Depth32Float_Stencil8 render target keeps its depth and stencil through residency moves, VRAM -> system memory ->
// VRAM (NullMoth patch 0019). The test holds most of VRAM through PascalGPU directly, as other processes would, so the
// render targets it then makes push the idle depth texture out; it checks every pixel with depth and stencil EQUAL tests,
// and tells where the texture is from the check's GPU time (system memory is ~15x slower). Then it lets the VRAM go and
// checks that the depth texture comes back.
// Build: clang -fobjc-arc -framework Metal -framework Foundation -framework IOKit -I../../include depth_move.m -o depth_move
// Run: ./depth_move [MB of render targets to make, default 1200]
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include "pascal_gpu_uapi.h"
#include <stdio.h>
#include <unistd.h>
static NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
 "struct V { float4 p [[position]]; };\n"
 "vertex V vs(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { float2 u = float2((i << 1) & 2, i & 2); V o; o.p = float4(u * 2 - 1, z, 1); return o; }\n"
 "fragment float4 fs() { return float4(1, 0, 0, 1); }\n";
static const int N = 2048;
static double lastMs; static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLRenderPipelineState> ps;
static unsigned check(id<MTLTexture> ds, float z, int stencil) {   // pixels that pass depth EQUAL z and stencil EQUAL stencil
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:N height:N mipmapped:NO];
    cd.usage = MTLTextureUsageRenderTarget; cd.storageMode = MTLStorageModeManaged; id<MTLTexture> c = [dev newTextureWithDescriptor:cd];
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new]; dd.depthCompareFunction = MTLCompareFunctionEqual; dd.depthWriteEnabled = NO;
    MTLStencilDescriptor *sd = [MTLStencilDescriptor new]; sd.stencilCompareFunction = MTLCompareFunctionEqual; dd.frontFaceStencil = sd; dd.backFaceStencil = sd;
    id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dd];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
    rp.colorAttachments[0].texture = c; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = ds; rp.depthAttachment.loadAction = MTLLoadActionLoad; rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.texture = ds; rp.stencilAttachment.loadAction = MTLLoadActionLoad; rp.stencilAttachment.storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps]; [e setDepthStencilState:dss]; [e setStencilReferenceValue:stencil]; [e setVertexBytes:&z length:4 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [e endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b synchronizeResource:c]; [b endEncoding];
    [cb commit]; [cb waitUntilCompleted]; lastMs = (cb.GPUEndTime - cb.GPUStartTime) * 1e3;
    static uint8_t px[N * N]; [c getBytes:px bytesPerRow:N fromRegion:MTLRegionMake2D(0, 0, N, N) mipmapLevel:0];
    unsigned n = 0; for (int i = 0; i < N * N; i++) n += px[i] == 255; return n;
}
static io_connect_t hogc; static uint32_t hogh[1024]; static int hogn;
static void hog(uint64_t leave) {   // take VRAM in 8 MB pieces until refused, then give back `leave` bytes
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("PascalGPU"));
    if (!s || IOServiceOpen(s, mach_task_self(), PGPU_UC_TYPE, &hogc)) { printf("cannot open PascalGPU\n"); exit(1); }
    while (hogn < 1024) { struct pgpu_mem_new_in i = { 8 << 20, 0x10000, PGPU_MEM_VRAM, 0 }; struct pgpu_mem_new_out o; size_t os = sizeof o;
        if (IOConnectCallStructMethod(hogc, PGPU_SEL_MEM_NEW, &i, sizeof i, &o, &os)) break; hogh[hogn++] = o.handle; }
    for (uint64_t back = 0; back < leave && hogn; back += 8 << 20) { struct pgpu_handle h = { hogh[--hogn], 0 }; IOConnectCallStructMethod(hogc, PGPU_SEL_MEM_FREE, &h, sizeof h, NULL, NULL); }
    printf("holding %d MB of VRAM\n", hogn * 8);
}
static void unhog(void) { while (hogn) { struct pgpu_handle h = { hogh[--hogn], 0 }; IOConnectCallStructMethod(hogc, PGPU_SEL_MEM_FREE, &h, sizeof h, NULL, NULL); } }
int main(int argc, char **argv) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"MX250"]) dev = d;
    if (!dev) { printf("no MX250\n"); return 1; }
    q = [dev newCommandQueue]; NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err]; if (!lib) { printf("lib: %s\n", err.description.UTF8String); return 1; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8; pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err]; if (!ps) { printf("pso: %s\n", err.description.UTF8String); return 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:N height:N mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> ds = [dev newTextureWithDescriptor:td];
    { MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];   // depth 0.25 and stencil 0x5A everywhere
      rp.depthAttachment.texture = ds; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 0.25; rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.texture = ds; rp.stencilAttachment.loadAction = MTLLoadActionClear; rp.stencilAttachment.clearStencil = 0x5A; rp.stencilAttachment.storeAction = MTLStoreActionStore;
      rp.renderTargetWidth = N; rp.renderTargetHeight = N;
      id<MTLCommandBuffer> cb = [q commandBuffer]; [[cb renderCommandEncoderWithDescriptor:rp] endEncoding]; [cb commit]; [cb waitUntilCompleted]; }
    unsigned a = check(ds, 0.25f, 0x5A), wrongz = check(ds, 0.5f, 0x5A), wrongs = check(ds, 0.25f, 0x33);
    check(ds, 0.25f, 0x5A); const double t0 = lastMs;
    printf("before: %u of %u pass (wrong depth %u, wrong stencil %u), check %.2f ms\n", a, N * N, wrongz, wrongs, t0);
    // idle the depth texture, then fill VRAM with colour textures until some must leave
    hog(512ull << 20);
    for (int i = 0; i < 64; i++) { id<MTLCommandBuffer> cb = [q commandBuffer]; [cb commit]; }
    NSMutableArray *fill = [NSMutableArray new]; int mb = argc > 1 ? atoi(argv[1]) : 1200;
    for (int i = 0; i < mb / 16; i++) {
        MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2048 height:2048 mipmapped:NO];
        fd.usage = MTLTextureUsageRenderTarget; fd.storageMode = MTLStorageModePrivate; id<MTLTexture> f = [dev newTextureWithDescriptor:fd]; [fill addObject:f];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new]; rp.colorAttachments[0].texture = f; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [q commandBuffer]; [[cb renderCommandEncoderWithDescriptor:rp] endEncoding]; [cb commit]; [cb waitUntilCompleted];
    }
    printf("filled %d MB of render targets\n", mb);
    unsigned b = check(ds, 0.25f, 0x5A), bz = check(ds, 0.5f, 0x5A), bs = check(ds, 0.25f, 0x33);
    check(ds, 0.25f, 0x5A); const double t1 = lastMs;
    printf("after the moves: %u of %u pass (wrong depth %u, wrong stencil %u), check %.2f ms\n", b, N * N, bz, bs, t1);
    [fill removeAllObjects]; unhog();
    // the way back depends on the pager's next scan with room for it: 0 to about 1 s here, so wait for it, at most 6 s
    const double w0 = CFAbsoluteTimeGetCurrent(); double took = 0;
    for (int i = 0; took < 6; i++) { id<MTLCommandBuffer> cb = [q commandBuffer]; [cb commit]; [cb waitUntilCompleted]; took = CFAbsoluteTimeGetCurrent() - w0;
        if (i % 50 == 0) { check(ds, 0.25f, 0x5A); if (lastMs < (t0 + t1) / 2) break; } }
    printf("waited %.0f ms for it to come back\n", took * 1e3);
    unsigned c2 = check(ds, 0.25f, 0x5A);
    check(ds, 0.25f, 0x5A); const double t2 = lastMs;
    printf("after page-on: %u of %u pass, check %.2f ms (%s)\n", c2, N * N, t2, t2 < (t0 + t1) / 2 ? "back in VRAM" : "STILL in system memory");
    const int moved = t1 > 2 * t0, back = t2 < (t0 + t1) / 2;
    if (!moved) printf("the depth texture did not leave VRAM (fill more, or hold more VRAM)\n");
    const int ok = a == N * N && !wrongz && !wrongs && b == N * N && !bz && !bs && c2 == N * N && moved && back;
    printf("%s\n", ok ? "PASS" : "FAIL"); return ok ? 0 : 1;
} }
