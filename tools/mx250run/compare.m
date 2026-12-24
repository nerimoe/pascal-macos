// GPUCompare: the same 3D scene drawn by the Intel GPU (left) and the MX250 (right), with frame rates.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdatomic.h>

static NSString *const kShader = @
"#include <metal_stdlib>\nusing namespace metal;\n"
"struct U { float2 size; float t; int steps; };\n"
"vertex float4 vs(uint i [[vertex_id]]) { return float4(float2((i << 1) & 2, i & 2) * 2 - 1, 0, 1); }\n"
"static float bulb(float3 p, thread float &trap) {\n"
"  float3 z = p; float dr = 1, r = 0; trap = 10;\n"
"  for (int i = 0; i < 7; i++) {\n"
"    r = length(z); if (r > 2) break;\n"
"    float th = acos(z.y / r) * 8, ph = atan2(z.z, z.x) * 8, r7 = pow(r, 7.0f);\n"
"    dr = r7 * 8 * dr + 1; z = r7 * r * float3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph)) + p;\n"
"    trap = min(trap, dot(z, z)); }\n"
"  return 0.5f * log(r) * r / dr; }\n"
"fragment float4 fs(float4 pos [[position]], constant U &u [[buffer(0)]]) {\n"
"  if (u.steps == 0) return float4(fract(pos.xy / 256 + u.t), 0.5f, 1);\n"
"  float2 q = (2 * pos.xy - u.size) / u.size.y; q.y = -q.y;\n"
"  float a = u.t * 0.6f; float3 ro = 2.6f * float3(sin(a), 0.35f * sin(a * 0.7f), cos(a));\n"
"  float3 f = normalize(-ro), s = normalize(cross(f, float3(0, 1, 0))), v = cross(s, f);\n"
"  float3 rd = normalize(q.x * s + q.y * v + 1.8f * f); float d = 0, tr = 0, e = 1; int i = 0;\n"
"  for (; i < u.steps; i++) { float3 p = ro + rd * d; e = bulb(p, tr); if (e < 0.0012f || d > 4.5f) break; d += e; }\n"
"  float3 c = mix(float3(0.02f, 0.03f, 0.07f), float3(0.10f, 0.14f, 0.25f), 0.5f + 0.5f * q.y);\n"
"  if (d < 4.5f) { float3 p = ro + rd * d; float x; float2 h = float2(0.0015f, 0);\n"
"    float3 n = normalize(float3(bulb(p + h.xyy, x) - bulb(p - h.xyy, x), bulb(p + h.yxy, x) - bulb(p - h.yxy, x), bulb(p + h.yyx, x) - bulb(p - h.yyx, x)));\n"
"    float3 l = normalize(float3(0.6f, 0.8f, 0.5f)); float sh = 1, t = 0.02f;\n"
"    for (int k = 0; k < 24; k++) { float g = bulb(p + n * 0.004f + l * t, x); sh = min(sh, 10 * g / t); t += clamp(g, 0.01f, 0.2f); if (g < 0.001f || t > 2) break; }\n"
"    float dif = max(dot(n, l), 0.0f) * saturate(sh), ao = 1 - float(i) / float(u.steps);\n"
"    float3 b = 0.55f + 0.45f * cos(6.28f * (tr * 0.8f + float3(0.0f, 0.18f, 0.38f)));\n"
"    c = b * (dif * float3(1.3f, 1.15f, 0.95f) + 0.35f * ao * float3(0.5f, 0.65f, 0.9f)) + pow(max(dot(reflect(rd, n), l), 0.0f), 24.0f) * 0.4f * saturate(sh); }\n"
"  return float4(sqrt(saturate(c)), 1); }\n";

typedef struct { float size[2]; float t; int32_t steps; } U;
static FILE *logf_; static int W = 960, H = 960, ST = 110;
static int envi(const char *k, int d) { const char *e = getenv(k); return e ? atoi(e) : d; }

@interface Pane : NSView
@property (strong) id<MTLDevice> dev;
@property (strong) NSTextField *label;
@property (strong) NSString *title;
@end
@implementation Pane { @public atomic_bool on; CAMetalLayer *ml; double fps; }
- (instancetype)initWithFrame:(NSRect)r device:(id<MTLDevice>)d title:(NSString *)t {
    if (!(self = [super initWithFrame:r])) return nil;
    _dev = d; _title = t; atomic_store(&on, true);
    ml = [CAMetalLayer layer]; ml.device = d; ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ml.drawableSize = CGSizeMake(W, H); ml.displaySyncEnabled = NO; ml.contentsGravity = kCAGravityResizeAspectFill; ml.masksToBounds = YES;
    self.layer = ml; self.wantsLayer = YES;
    _label = [NSTextField labelWithString:t]; _label.font = [NSFont monospacedDigitSystemFontOfSize:22 weight:NSFontWeightSemibold];
    _label.textColor = NSColor.whiteColor; _label.frame = NSMakeRect(16, r.size.height - 48, r.size.width - 32, 32);
    _label.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable; [self addSubview:_label];
    return self; }
- (void)run {
    NSError *e = nil; id<MTLLibrary> lib = [_dev newLibraryWithSource:kShader options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = ml.pixelFormat;
    id<MTLRenderPipelineState> ps = lib ? [_dev newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
    if (!ps) { fprintf(logf_, "%s: %s\n", _title.UTF8String, e.description.UTF8String); fflush(logf_); return; }
    id<MTLCommandQueue> q = [_dev newCommandQueue]; dispatch_semaphore_t sem = dispatch_semaphore_create(2);
    double t0 = CACurrentMediaTime(), last = t0; int n = 0; __block double gpu = 0; __block int errs = 0;
    for (;;) @autoreleasepool {
        if (!atomic_load(&on)) { usleep(50000); last = CACurrentMediaTime(); n = 0; continue; }
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        id<CAMetalDrawable> d = [ml nextDrawable]; if (!d) { dispatch_semaphore_signal(sem); usleep(10000); continue; }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        U u = { { W, H }, (float)fmod(CACurrentMediaTime(), 1000), ST };
        [re setRenderPipelineState:ps]; [re setFragmentBytes:&u length:sizeof u atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [re endEncoding];
        [cb presentDrawable:d];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { gpu = c.GPUEndTime - c.GPUStartTime; if (c.error) errs++; dispatch_semaphore_signal(sem); }];
        [cb commit]; n++;
        double now = CACurrentMediaTime();
        if (now - last >= 1) {
            fps = n / (now - last); n = 0; last = now; NSString *s = [NSString stringWithFormat:@"%@   %.0f FPS", _title, fps];
            fprintf(logf_, "%.0f %s %.1f fps, gpu %.1f ms, errors %d\n", now - t0, _title.UTF8String, fps, gpu * 1e3, errs); fflush(logf_);
            dispatch_async(dispatch_get_main_queue(), ^{ self.label.stringValue = s; }); } } }
@end

@interface App : NSObject <NSApplicationDelegate> @end
@implementation App { NSWindow *w; Pane *a, *b; }
- (void)mode:(NSSegmentedControl *)c {
    atomic_store(&a->on, c.selectedSegment != 2); atomic_store(&b->on, c.selectedSegment != 1);
    if (c.selectedSegment == 2) a.label.stringValue = [a.title stringByAppendingString:@"   暂停"];
    if (c.selectedSegment == 1) b.label.stringValue = [b.title stringByAppendingString:@"   暂停"]; }
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    id<MTLDevice> ig = nil, nv = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@"NVIDIA"]) nv = d; else ig = d;
    if (!nv || !ig) { NSAlert *al = [NSAlert new]; al.messageText = nv ? @"没有找到核显" : @"没有找到 MX250"; [al runModal]; [NSApp terminate:nil]; return; }
    w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1200, 640) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    w.title = @"核显 vs MX250"; w.releasedWhenClosed = NO; NSView *v = w.contentView;
    a = [[Pane alloc] initWithFrame:NSMakeRect(0, 40, 599, 600) device:ig title:@"核显"]; b = [[Pane alloc] initWithFrame:NSMakeRect(601, 40, 599, 600) device:nv title:@"MX250"];
    [v addSubview:a]; [v addSubview:b];
    NSSegmentedControl *s = [NSSegmentedControl segmentedControlWithLabels:@[@"同时跑", @"只跑核显", @"只跑 MX250"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(mode:)];
    s.selectedSegment = 0; [s sizeToFit]; s.frame = NSMakeRect((1200 - s.frame.size.width) / 2, 8, s.frame.size.width, 24); [v addSubview:s];
    const char *m = getenv("MODE"); if (m) { s.selectedSegment = atoi(m); [self mode:s]; }
    [w center]; [w makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
    [NSThread detachNewThreadWithBlock:^{ [self->a run]; }]; [NSThread detachNewThreadWithBlock:^{ [self->b run]; }]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)x { return YES; }
@end
int main(void) { @autoreleasepool {
    W = envi("W", W); H = envi("H", H); ST = envi("STEPS", ST);
    logf_ = fopen("/tmp/gpucompare.log", "w"); if (!logf_) logf_ = stderr;
    NSApplication *app = NSApplication.sharedApplication; app.activationPolicy = NSApplicationActivationPolicyRegular; static App *d; d = [App new]; app.delegate = d; [app run]; } }
