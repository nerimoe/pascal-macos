// fill rate: N full-target layers per frame, in Gpixel/s
#import <Metal/Metal.h>
int main(int ac, char **av) { @autoreleasepool {
  const char *want = ac > 1 ? av[1] : "NVIDIA"; int W = 2560, H = 1600, N = 16;
  id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@(want)]) d = x;
  NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; struct V { float4 p [[position]]; float2 t; }; vertex V v(uint i [[vertex_id]], uint n [[instance_id]]) { V o; float2 q = float2(i & 1, i >> 1); o.p = float4(q * 2 - 1, 0, 1); o.t = q + n * 0.001f; return o; } fragment half4 plain(V i [[stage_in]]) { return half4(0.2h, 0.3h, 0.4h, 0.5h); } fragment half4 tex(V i [[stage_in]], texture2d<half> t [[texture(0)]]) { constexpr sampler s(filter::linear, address::repeat); return t.sample(s, i.t) * 0.5h; }" options:nil error:&e];
  if (!l) { printf("%s\n", e.description.UTF8String); return 1; }
  id<MTLCommandQueue> q = [d newCommandQueue]; MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO]; td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> rt = [d newTextureWithDescriptor:td]; td.width = td.height = 2048; id<MTLTexture> src = [d newTextureWithDescriptor:td]; printf("%s\n", d.name.UTF8String);
  for (int c = 0; c < 8; c++) { int blend = c & 1, texd = c & 2, depthless = 1; (void)depthless; MTLPixelFormat f = MTLPixelFormatBGRA8Unorm; id<MTLTexture> t = rt;
    if (c & 4) { f = MTLPixelFormatRGBA16Float; td.pixelFormat = f; td.width = W; td.height = H; t = [d newTextureWithDescriptor:td]; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:texd ? @"tex" : @"plain"]; pd.colorAttachments[0].pixelFormat = f;
    if (blend) { pd.colorAttachments[0].blendingEnabled = YES; pd.colorAttachments[0].sourceRGBBlendFactor = pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne; pd.colorAttachments[0].destinationRGBBlendFactor = pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha; }
    id<MTLRenderPipelineState> ps = [d newRenderPipelineStateWithDescriptor:pd error:&e]; double best = 1e9;
    for (int k = 0; k < 12; k++) { id<MTLCommandBuffer> cb = [q commandBuffer]; MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = t; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:ps]; [r setFragmentTexture:src atIndex:0]; [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:N]; [r endEncoding]; [cb commit]; [cb waitUntilCompleted]; double s = cb.GPUEndTime - cb.GPUStartTime; if (k > 4 && s < best) best = s; }
    printf("%-7s %-8s %-6s %6.2f Gpix/s  %.2f ms per layer\n", c & 4 ? "rgba16f" : "bgra8", texd ? "textured" : "flat", blend ? "blend" : "", (double)W * H * N / best / 1e9, best / N * 1e3); } } }
