// Loaded into one process by mx250run: makes the MX250 its default Metal device.
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
extern id<MTLDevice> CGDirectDisplayCopyCurrentMetalDevice(CGDirectDisplayID);
// The plugin may leave a drawn surface in VRAM until someone else is about to read it (NVMTLSurfacesOnDemand). These are
// the ways out of the process: a layer commit and any other Mach port or XPC object of the surface, and a CPU lock.
static void (*_Atomic will)(IOSurfaceRef, int); static const void *_Atomic plugin;
// Frames without the wait for their copies. Chrome draws a frame, waits until its surfaces hold it, commits the layers and only
// then starts the next frame; the copies over PCIe are 6 ms of that. Here the layers are committed at once with a Core
// Animation fence: WindowServer keeps showing the old frame until a second context of this process commits with the same fence,
// which happens when the copies are done. One frame may be on its way; a surface that no fence covers is waited for where its
// port is made. In Chromium's GPU process, or with MX250_FENCE=1; MX250_FENCE=0 turns it off.
@interface CAContext : NSObject
+ (CAContext *)contextWithCGSConnection:(unsigned)c options:(NSDictionary *)o;
- (mach_port_t)createFencePort; - (void)setFencePort:(mach_port_t)p; @property (strong) CALayer *layer;
@end
@interface CALayer (MX250) - (CAContext *)context; @end
extern unsigned CGSMainConnectionID(void);
static void *(*pending)(IOSurfaceRef, int); static void (*pendingWait)(void *, int);
static NSMutableSet *covered; static CAContext *helper; static dispatch_queue_t releaseQ; static dispatch_semaphore_t ahead; static int fenceMode;   // 2: no fence at all, for the test that has to notice
static __thread void *shownHere;   // NSMutableArray of { layer, surface, token }: set since this thread's last commit
static void (*setContentsWas)(id, SEL, id); static void (*commitWas)(id, SEL);
static void my_setContents(CALayer *self, SEL c, id v) {
    setContentsWas(self, c, v); if (!v || CFGetTypeID((__bridge CFTypeRef)v) != IOSurfaceGetTypeID()) return;
    void *t = pending((__bridge IOSurfaceRef)v, 1); if (!t) return;
    if (!shownHere) shownHere = (void *)CFBridgingRetain([NSMutableArray new]);
    NSMutableArray *list = (__bridge NSMutableArray *)shownHere; [list addObject:@[ self, v, [NSValue valueWithPointer:t] ]];
    // a commit that does not come through +[CATransaction commit] (an implicit one) leaves these here: their ports wait in my_port
    if (list.count > 256) { pendingWait([list[0][2] pointerValue], 0); [list removeObjectAtIndex:0]; } }
static void my_commit(id self, SEL c) {
    NSArray *set = shownHere ? CFBridgingRelease(shownHere) : nil; shownHere = NULL; if (!set) { commitWas(self, c); return; }
    NSMapTable *ports = [NSMapTable strongToStrongObjectsMapTable]; NSMutableArray *held = [NSMutableArray new], *tokens = [NSMutableArray new]; const BOOL slot = !dispatch_semaphore_wait(ahead, dispatch_time(0, 500000000));
    for (NSArray *e in set) { CAContext *x = [(CALayer *)e[0] context]; void *t = [e[2] pointerValue]; NSNumber *p = x ? [ports objectForKey:x] : nil;
        if (x && !p && slot) { p = fenceMode == 2 ? @1 : @([x createFencePort]); if (p.unsignedIntValue) [ports setObject:p forKey:x]; }
        if (!p.unsignedIntValue) { pendingWait(t, 0); continue; }   // my_port waits for it
        IOSurfaceRef s = (__bridge IOSurfaceRef)e[1]; IOSurfaceIncrementUseCount(s); [held addObject:e[1]]; [tokens addObject:e[2]]; @synchronized (covered) { [covered addObject:@(IOSurfaceGetID(s))]; } }
    commitWas(self, c); NSArray *all = ports.objectEnumerator.allObjects;
    dispatch_async(releaseQ, ^{ for (NSValue *t in tokens) pendingWait(t.pointerValue, 1);
        @synchronized (covered) { for (id s in held) [covered removeObject:@(IOSurfaceGetID((__bridge IOSurfaceRef)s))]; }
        if (fenceMode == 1) for (NSNumber *p in all) { [CATransaction begin]; [helper setFencePort:p.unsignedIntValue]; helper.layer.zPosition = helper.layer.zPosition > 1e6 ? 0 : helper.layer.zPosition + 1; [CATransaction commit]; [CATransaction flush]; mach_port_deallocate(mach_task_self(), p.unsignedIntValue); }
        if (slot) dispatch_semaphore_signal(ahead);
        // WindowServer takes the surfaces into use when it applies the commit: until then they must not look free to the browser
        dispatch_after(dispatch_time(0, 50000000), releaseQ, ^{ for (id s in held) IOSurfaceDecrementUseCount((__bridge IOSurfaceRef)s); }); }); }
static void fences(void *h) {
    const char *e = getenv("MX250_FENCE"); int gpu = 0; for (NSString *a in NSProcessInfo.processInfo.arguments) gpu |= [a isEqualToString:@"--type=gpu-process"]; fenceMode = e ? atoi(e) : gpu; if (!fenceMode) return;
    pending = (void *(*)(IOSurfaceRef, int))dlsym(h, "NVMTLSurfacePending"); pendingWait = (void (*)(void *, int))dlsym(h, "NVMTLSurfacePendingWait"); void (*fenced)(int) = (void (*)(int))dlsym(h, "NVMTLSurfacesFenced"); Class c = NSClassFromString(@"CAContext");
    if (!pending || !pendingWait || !fenced || ![c instancesRespondToSelector:@selector(createFencePort)] || ![c instancesRespondToSelector:@selector(setFencePort:)] || ![CALayer instancesRespondToSelector:@selector(context)]) { pending = NULL; return; }
    covered = [NSMutableSet new]; ahead = dispatch_semaphore_create(1); releaseQ = dispatch_queue_create("mx250.fence", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_async(dispatch_get_main_queue(), ^{ helper = [c contextWithCGSConnection:CGSMainConnectionID() options:@{}]; helper.layer = [CALayer layer]; [CATransaction flush]; if (!helper) return;
        setContentsWas = (void (*)(id, SEL, id))method_setImplementation(class_getInstanceMethod(CALayer.class, @selector(setContents:)), (IMP)my_setContents);
        commitWas = (void (*)(id, SEL))method_setImplementation(class_getClassMethod(CATransaction.class, @selector(commit)), (IMP)my_commit); fenced(1); }); }
static void await(IOSurfaceRef s) { void *t = pending ? pending(s, 0) : NULL; if (t) pendingWait(t, 1); }
static BOOL isCovered(IOSurfaceRef s) { if (!pending) return NO; @synchronized (covered) { return [covered containsObject:@(IOSurfaceGetID(s))]; } }
static void on_demand(void) {
    Class c = objc_getClass("NVMTLTexture"); const char *f = c ? class_getImageName(c) : NULL; void *h = f ? dlopen(f, RTLD_LAZY | RTLD_NOLOAD) : NULL; if (!h) return;
    int (*on)(void) = (int (*)(void))dlsym(h, "NVMTLSurfacesOnDemand"); void (*w)(IOSurfaceRef, int) = (void (*)(IOSurfaceRef, int))dlsym(h, "NVMTLSurfaceWillBeRead");
    Dl_info d; if (!on || !w || !dladdr((void *)w, &d)) return;
    int browser = getenv("MX250_FENCE") != NULL; for (NSString *x in NSProcessInfo.processInfo.arguments) browser |= [x isEqualToString:@"--type=gpu-process"]; if (!browser) return;   // games and other apps: as without this
    plugin = d.dli_fbase; will = w; if (!on()) { will = NULL; return; } fences(h); }
// Who called: dladdr was 4% of Chrome's GPU thread. The callers are a handful of fixed places, so each thread remembers its last answers.
static int from(const void *ra, const void *base, const char *name) {
    static __thread struct { const void *ra, *base; const char *name; int is; } seen[16]; static __thread unsigned next;
    for (unsigned i = 0; i < 16; i++) if (seen[i].ra == ra && seen[i].base == base && seen[i].name == name) return seen[i].is;
    Dl_info d; const int is = dladdr(ra, &d) && ((base && d.dli_fbase == base) || (name && d.dli_fname && strstr(d.dli_fname, name)));
    const unsigned i = next++ & 15; seen[i].ra = ra; seen[i].base = base; seen[i].name = name; seen[i].is = is; return is; }
static IOReturn my_lock(IOSurfaceRef s, IOSurfaceLockOptions o, uint32_t *seed) {
    void (*w)(IOSurfaceRef, int) = will; if (w && s && !from(__builtin_return_address(0), plugin, NULL)) { w(s, 0); await(s); } return IOSurfaceLock(s, o, seed); }
static mach_port_t my_port(IOSurfaceRef s) { void (*w)(IOSurfaceRef, int) = will; const int ca = from(__builtin_return_address(0), NULL, "/QuartzCore"); if (w && s && !(ca && isCovered(s))) { w(s, ca ? 1 : 2); await(s); } return IOSurfaceCreateMachPort(s); }
static xpc_object_t my_xpc(IOSurfaceRef s) { void (*w)(IOSurfaceRef, int) = will; if (w && s) { w(s, 2); await(s); } return IOSurfaceCreateXPCObject(s); }
static id<MTLDevice> nv(void) {
    static id<MTLDevice> d; static dispatch_once_t o;
    dispatch_once(&o, ^{ for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"NVIDIA"]) d = x;
        if (d) on_demand();
        fprintf(stderr, "mx250run: pid %d %s\n", getpid(), d ? d.name.UTF8String : "MX250 not found, using the default GPU"); });
    return d; }
static id<MTLDevice> my_default(void) NS_RETURNS_RETAINED { id<MTLDevice> d = nv(); return d ?: MTLCreateSystemDefaultDevice(); }
static NSArray *my_all(void) NS_RETURNS_RETAINED {
    id<MTLDevice> d = nv(); return d ? @[d] : MTLCopyAllDevices(); }
static id<MTLDevice> my_cg(CGDirectDisplayID i) NS_RETURNS_RETAINED { id<MTLDevice> d = nv(); return d ?: CGDirectDisplayCopyCurrentMetalDevice(i); }
#define IP(n, o) __attribute__((used, section("__DATA,__interpose"))) static const struct { const void *a, *b; } ip_##o = { (const void *)n, (const void *)o };
IP(my_default, MTLCreateSystemDefaultDevice)
IP(my_all, MTLCopyAllDevices)
IP(my_cg, CGDirectDisplayCopyCurrentMetalDevice)
IP(my_lock, IOSurfaceLock)
IP(my_port, IOSurfaceCreateMachPort)
IP(my_xpc, IOSurfaceCreateXPCObject)
