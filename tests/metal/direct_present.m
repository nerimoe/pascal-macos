// Drawables presented by the app itself from a scheduled handler, as Unity 6 does ([drawable present], not
// -presentDrawable:). Frames alternate dark and light and take ~10 ms of fragment work each. The plugin's present probe
// (NVMTL_PRESENT_PROBE=1) samples every surface as it is handed to the compositor and again 4, 16 and 40 ms later; this
// test reads that log back: each handed-over surface must hold its own finished frame and must not change after.
// Run: NVMTL_PROCESS_ENV=1 NVMTL_PRESENT_PROBE=1 NVMTL_LOG_PATH=$TMPDIR/dp.log ./direct_present $TMPDIR/dp.log
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdio.h>
int main(int ac, char **av) { @autoreleasepool {
  if (ac < 2) { fprintf(stderr, "usage: direct_present LOG\n"); return 2; }
  const int W = 1920, H = 1080, N = 120; id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"NVIDIA"]) d = x;
  if (!d) { printf("SKIP: no NVIDIA device\n"); return 0; }
  NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(float2(i & 1, i >> 1) * 2 - 1, 0, 1); }"
    "fragment float4 f(float4 p [[position]], constant float &c [[buffer(0)]]) { float a = 0; for (int k = 0; k < 64; k++) a += sin(p.x * 0.01f + k) * 1e-6f; return float4(c + a, c + a, c + a, 1); }" options:nil error:&e];
  MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  id<MTLRenderPipelineState> ps = [d newRenderPipelineStateWithDescriptor:pd error:&e]; id<MTLCommandQueue> q = [d newCommandQueue];
  CAMetalLayer *ml = [CAMetalLayer layer]; ml.device = d; ml.drawableSize = CGSizeMake(W, H); ml.maximumDrawableCount = 3; ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
  id<MTLCommandBuffer> last = nil;
  for (int n = 0; n < N; n++) @autoreleasepool {
    id<CAMetalDrawable> dr = [ml nextDrawable]; id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp]; float c = (n & 1) ? 0.8f : 0.15f;
    [r setRenderPipelineState:ps]; [r setFragmentBytes:&c length:4 atIndex:0]; for (int k = 0; k < 6; k++) [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4]; [r endEncoding];
    [cb addScheduledHandler:^(id<MTLCommandBuffer> b) { [dr present]; }];
    [cb commit]; last = cb; }
  [last waitUntilCompleted]; usleep(300000);
  FILE *f = fopen(av[1], "r"); if (!f) { printf("FAIL: no probe log %s (NVMTL_PROCESS_ENV=1 NVMTL_PRESENT_PROBE=1 NVMTL_LOG_PATH=...)\n", av[1]); return 1; }
  char line[1024]; int frames = 0, wrong = 0, changed = 0;
  while (fgets(line, sizeof line, f)) {
    const char *p; unsigned fr; double mean;
    if ((p = strstr(line, "probe f=")) && sscanf(p, "probe f=%u", &fr) == 1 && (p = strstr(line, "mean=")) && sscanf(p, "mean=%lf", &mean) == 1) {
      const double want = (fr & 1) ? 0.8 * 255 : 0.15 * 255; frames++;   // sRGB-free BGRA8: the stored value is c * 255
      if (fabs(mean - want) > 6) { if (wrong++ < 5) printf("frame %u handed over with mean %.1f, its own frame is %.1f\n", fr, mean, want); }
    } else if (strstr(line, "probe+ f=")) { if (changed++ < 5) printf("changed after hand-over: %s", strstr(line, "probe+")); }
  }
  fclose(f);
  printf("%d frames handed over, %d not their own finished frame, %d changed after hand-over\n", frames, wrong, changed);
  if (frames < N * 9 / 10) { printf("FAIL: the probe saw %d of %d presents\n", frames, N); return 1; }
  printf(wrong || changed ? "FAIL\n" : "PASS\n"); return wrong || changed ? 1 : 0; } }
