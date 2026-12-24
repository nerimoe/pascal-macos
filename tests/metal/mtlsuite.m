// mtlsuite: broad Metal feature-conformance suite for the MX250
// (NullMoth NVMTLDriver -> AIR->SPIR-V translator -> Mesa NVK/NAK sm61 -> kernel driver).
// Each test is independent, checks GPU results against a CPU reference and prints
//   TEST <name> PASS|FAIL|TIMEOUT|SKIP <detail>
// followed by SUMMARY / RESULT lines. All shaders are compiled at run time.
//
//   clang -fobjc-arc -O2 -o /tmp/mtlsuite mtlsuite.m -framework Metal -framework Foundation
//   NVMTL_ENABLE=1 /tmp/mtlsuite [-l] [-p] [-x] [-t sec] [filter]
//     -l       list test names
//     filter   run tests whose name contains <filter> (exact match with -x)
//     -p       run every selected test in its own child process (clean GPU state per
//              test, crash/hang isolation); MTLSUITE_LOGDIR=<dir> gives each child
//              NVMTL_LOG_PATH=<dir>/nvmtl-<test>.log and prints its tail on failure
//     -t sec   command-buffer completion deadline (default 10)
//     -e a,b   exclude the named tests
//   MTLSUITE_DEVICE=<substring> selects another device (default: NVIDIA / MX250).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <signal.h>
#include <spawn.h>
#include <poll.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>
#include <sys/wait.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <time.h>
#include <limits.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wgnu-folding-constant"

extern char **environ;

enum { R_PASS, R_FAIL, R_TIMEOUT, R_SKIP };
static const char *const kVerdict[] = { "PASS", "FAIL", "TIMEOUT", "SKIP" };
static id<MTLDevice> gDev;
static id<MTLCommandQueue> gQ;
static char gDet[16384];
static double gTimeout = 10.0;
static char gCur[128];

// ------------------------------------------------------------------ infrastructure
static NSString *oneline(NSString *s)
{
    return [[s stringByReplacingOccurrencesOfString:@"\r" withString:@""] stringByReplacingOccurrencesOfString:@"\n"
                                                                                                     withString:@" | "];
}
static NSString *errstr(NSError *e)
{
    if (!e)
        return @"(no NSError)";
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@ [%@ %ld]", e.localizedDescription, e.domain, (long)e.code];
    NSError *u = e.userInfo[NSUnderlyingErrorKey];
    if (u)
        [s appendFormat:@" underlying: %@", u.localizedDescription];
    return oneline(s);
}
static void raisev(NSString *name, const char *fmt, va_list a)
{
    char b[12000];
    vsnprintf(b, sizeof b, fmt, a);
    NSString *r = [NSString stringWithUTF8String:b] ?: @"(detail not UTF-8)";
    @throw [NSException exceptionWithName:name reason:r userInfo:nil];
}
__attribute__((noreturn, format(printf, 1, 2))) static void failf(const char *fmt, ...)
{
    va_list a;
    va_start(a, fmt);
    raisev(@"FAIL", fmt, a);
    __builtin_unreachable();
}
__attribute__((noreturn, format(printf, 1, 2))) static void skipf(const char *fmt, ...)
{
    va_list a;
    va_start(a, fmt);
    raisev(@"SKIP", fmt, a);
    __builtin_unreachable();
}
__attribute__((noreturn, format(printf, 1, 2))) static void timeoutf(const char *fmt, ...)
{
    va_list a;
    va_start(a, fmt);
    raisev(@"TIMEOUT", fmt, a);
    __builtin_unreachable();
}
__attribute__((format(printf, 1, 2))) static int okf(const char *fmt, ...)
{
    va_list a;
    va_start(a, fmt);
    vsnprintf(gDet, sizeof gDet, fmt, a);
    va_end(a);
    return R_PASS;
}
#define CHECK(c, ...)                                                                                                  \
    do {                                                                                                               \
        if (!(c))                                                                                                      \
            failf(__VA_ARGS__);                                                                                        \
    } while (0)
#define MSL(...) @"#include <metal_stdlib>\nusing namespace metal;\n" #__VA_ARGS__

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

// A dedicated nonblocking pipe keeps optional diagnostics out of GPU/log-file I/O.
static void stage(const char *name)
{
    static int fd = -2;
    static unsigned sequence;
    if (fd == -2) {
        const char *value = getenv("MTLSUITE_STAGE_FD");
        char *end = NULL;
        long parsed = value ? strtol(value, &end, 10) : -1;
        fd = value && *value && end && !*end && parsed >= 3 && parsed <= INT_MAX ? (int)parsed : -1;
    }
    if (fd < 0) return;
    char line[512];
    int n = snprintf(line, sizeof line, "%d %u %.9f %s %s\n", getpid(), ++sequence, now(), name, gCur);
    if (n > 0 && (size_t)n < sizeof line) (void)write(fd, line, (size_t)n);
}
// MTLSUITE_NOGATE=1 runs feature-gated tests even when the device does not claim the family
static int gated(void) { return getenv("MTLSUITE_NOGATE") == NULL; }

// Commit (if needed) and wait with a deadline; TIMEOUT / FAIL by exception.
static void waitcb(id<MTLCommandBuffer> cb, const char *what)
{
    stage("cb-commit-enter");
    if (cb.status < MTLCommandBufferStatusCommitted)
        [cb commit];
    stage("cb-commit-return");
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cb waitUntilCompleted];
        dispatch_semaphore_signal(s);
    });
    stage("cb-wait-enter");
    long timedOut = dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gTimeout * NSEC_PER_SEC)));
    stage(timedOut ? "cb-wait-timeout" : "cb-wait-return");
    if (timedOut)
        timeoutf("%s: command buffer not complete after %.0f s (status %ld)", what, gTimeout, (long)cb.status);
    if (cb.status != MTLCommandBufferStatusCompleted || cb.error)
        failf("%s: command buffer status %ld error: %s", what, (long)cb.status, errstr(cb.error).UTF8String);
}

static uint32_t gRng = 0x12345678u;
static uint32_t rnd(void)
{
    gRng ^= gRng << 13;
    gRng ^= gRng >> 17;
    gRng ^= gRng << 5;
    return gRng;
}
static float frand(float lo, float hi) { return lo + (hi - lo) * (float)(rnd() >> 8) * (1.0f / 16777216.0f); }
static int fnear(double got, double want, double rel, double abs_)
{
    if (isnan(want))
        return isnan(got);
    if (isinf(want))
        return got == want;
    return fabs(got - want) <= abs_ + rel * fabs(want);
}

static id<MTLBuffer> newbuf(NSUInteger len, MTLResourceOptions o)
{
    id<MTLBuffer> b = [gDev newBufferWithLength:len options:o];
    CHECK(b, "newBufferWithLength:%lu options:%#lx returned nil", (unsigned long)len, (unsigned long)o);
    return b;
}
static id<MTLBuffer> sbufv(NSUInteger len, int v)
{
    id<MTLBuffer> b = newbuf(len, MTLResourceStorageModeShared);
    memset(b.contents, v, len);
    return b;
}
static id<MTLBuffer> sbuf(NSUInteger len) { return sbufv(len, 0); }
static id<MTLBuffer> sbufd(const void *p, NSUInteger len)
{
    id<MTLBuffer> b = newbuf(len, MTLResourceStorageModeShared);
    memcpy(b.contents, p, len);
    return b;
}

static id<MTLLibrary> mklibo(NSString *src, MTLCompileOptions *o)
{
    NSError *e = nil;
    stage("library-compile-enter");
    id<MTLLibrary> l = [gDev newLibraryWithSource:src options:o error:&e];
    stage("library-compile-return");
    CHECK(l, "compile: %s", errstr(e).UTF8String);
    return l;
}
static id<MTLLibrary> mklib(NSString *src) { return mklibo(src, nil); }
static id<MTLFunction> mkfn(id<MTLLibrary> l, NSString *n)
{
    stage("function-lookup-enter");
    id<MTLFunction> f = [l newFunctionWithName:n];
    stage("function-lookup-return");
    CHECK(f, "function %s not found in library (names: %s)", n.UTF8String,
          [l.functionNames componentsJoinedByString:@","].UTF8String);
    return f;
}
static id<MTLComputePipelineState> mkcpsf(id<MTLFunction> f)
{
    NSError *e = nil;
    stage("compute-pipeline-enter");
    id<MTLComputePipelineState> p = [gDev newComputePipelineStateWithFunction:f error:&e];
    stage("compute-pipeline-return");
    CHECK(p, "compute pipeline %s: %s", f.name.UTF8String, errstr(e).UTF8String);
    return p;
}
static id<MTLComputePipelineState> mkcps(id<MTLLibrary> l, NSString *n) { return mkcpsf(mkfn(l, n)); }
static id<MTLRenderPipelineState> mkrps(MTLRenderPipelineDescriptor *d, const char *what)
{
    NSError *e = nil;
    stage("render-pipeline-enter");
    id<MTLRenderPipelineState> p = [gDev newRenderPipelineStateWithDescriptor:d error:&e];
    stage("render-pipeline-return");
    CHECK(p, "render pipeline %s: %s", what, errstr(e).UTF8String);
    return p;
}

typedef void (^EncBlk)(id<MTLComputeCommandEncoder> e);
static void compute(EncBlk blk)
{
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    blk(e);
    [e endEncoding];
    waitcb(cb, "compute");
}
// args: id<MTLBuffer> -> setBuffer (next buffer index), NSData -> setBytes, id<MTLTexture> -> setTexture
static void bindArgs(id<MTLComputeCommandEncoder> e, NSArray *args)
{
    NSUInteger bi = 0, ti = 0;
    for (id a in args) {
        if ([a isKindOfClass:[NSData class]])
            [e setBytes:[a bytes] length:[a length] atIndex:bi++];
        else if ([a respondsToSelector:@selector(contents)])
            [e setBuffer:a offset:0 atIndex:bi++];
        else if ([a respondsToSelector:@selector(textureType)])
            [e setTexture:a atIndex:ti++];
        else
            bi++;
    }
}
static void run1d(id<MTLComputePipelineState> ps, NSArray *args, NSUInteger n, NSUInteger tg)
{
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        bindArgs(e, args);
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
    });
}
static void run2d(id<MTLComputePipelineState> ps, NSArray *args, NSUInteger w, NSUInteger h)
{
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        bindArgs(e, args);
        [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    });
}
static NSData *D(const void *p, size_t n) { return [NSData dataWithBytes:p length:n]; }
static NSData *U32(uint32_t v) { return D(&v, 4); }

// half <-> float (round to nearest even)
static uint16_t f2h(float f)
{
    uint32_t x;
    memcpy(&x, &f, 4);
    uint32_t sign = (x >> 16) & 0x8000, e8 = (x >> 23) & 0xff, mant = x & 0x7fffff;
    if (e8 == 0xff)
        return (uint16_t)(sign | 0x7c00 | (mant ? 0x200 : 0));
    int32_t exp = (int32_t)e8 - 127 + 15;
    if (exp >= 31)
        return (uint16_t)(sign | 0x7c00);
    if (exp <= 0) {
        if (exp < -10)
            return (uint16_t)sign;
        mant |= 0x800000;
        uint32_t shift = (uint32_t)(14 - exp), h = mant >> shift, rem = mant & ((1u << shift) - 1), hf = 1u << (shift - 1);
        if (rem > hf || (rem == hf && (h & 1)))
            h++;
        return (uint16_t)(sign | h);
    }
    uint32_t h = ((uint32_t)exp << 10) | (mant >> 13), rem = mant & 0x1fff;
    if (rem > 0x1000 || (rem == 0x1000 && (h & 1)))
        h++;
    return (uint16_t)(sign | h);
}
static float h2f(uint16_t h)
{
    uint32_t s = (uint32_t)(h & 0x8000) << 16, e = (h >> 10) & 0x1f, m = h & 0x3ff, x;
    if (e == 0) {
        float v = ldexpf((float)m, -24);
        return s ? -v : v;
    }
    if (e == 31)
        x = s | 0x7f800000 | (m << 13);
    else
        x = s | ((e + 112) << 23) | (m << 13);
    float f;
    memcpy(&f, &x, 4);
    return f;
}

// textures
static MTLTextureDescriptor *td2d(MTLPixelFormat f, NSUInteger w, NSUInteger h, BOOL mip, MTLTextureUsage u, MTLStorageMode sm)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:mip];
    d.usage = u;
    d.storageMode = sm;
    return d;
}
static id<MTLTexture> newtex(MTLTextureDescriptor *d)
{
    id<MTLTexture> t = [gDev newTextureWithDescriptor:d];
    CHECK(t, "newTextureWithDescriptor(fmt %lu type %lu %lux%lux%lu mips %lu arr %lu samples %lu storage %lu usage %#lx) returned nil",
          (unsigned long)d.pixelFormat, (unsigned long)d.textureType, (unsigned long)d.width, (unsigned long)d.height,
          (unsigned long)d.depth, (unsigned long)d.mipmapLevelCount, (unsigned long)d.arrayLength,
          (unsigned long)d.sampleCount, (unsigned long)d.storageMode, (unsigned long)d.usage);
    return t;
}
static NSUInteger lvl(NSUInteger v, NSUInteger level) { return MAX((NSUInteger)1, v >> level); }
// blit texture slice/level to a shared buffer; returns bytes
static NSData *readtexo(id<MTLTexture> t, NSUInteger slice, NSUInteger level, NSUInteger bpp, MTLBlitOption opt)
{
    NSUInteger w = lvl(t.width, level), h = lvl(t.height, level),
               d = t.textureType == MTLTextureType3D ? lvl(t.depth, level) : 1;
    id<MTLBuffer> b = sbufv(w * h * d * bpp, 0xcd);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w, h, d) toBuffer:b destinationOffset:0 destinationBytesPerRow:w * bpp
    destinationBytesPerImage:w * h * bpp options:opt];
    [be endEncoding];
    waitcb(cb, "readback blit");
    return [NSData dataWithBytes:b.contents length:b.length];
}
static NSData *readtex(id<MTLTexture> t, NSUInteger slice, NSUInteger level, NSUInteger bpp)
{
    return readtexo(t, slice, level, bpp, MTLBlitOptionNone);
}
// upload via shared staging buffer + blit (works for private textures)
static void uploado(id<MTLTexture> t, NSUInteger slice, NSUInteger level, MTLOrigin o, MTLSize sz, const void *p,
                    NSUInteger bpr, NSUInteger bpi, MTLBlitOption opt)
{
    id<MTLBuffer> b = sbufd(p, bpi * sz.depth);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bpi sourceSize:sz toTexture:t
      destinationSlice:slice destinationLevel:level destinationOrigin:o options:opt];
    [be endEncoding];
    waitcb(cb, "upload blit");
}
static void upload(id<MTLTexture> t, NSUInteger slice, NSUInteger level, const void *p, NSUInteger bpp)
{
    NSUInteger w = lvl(t.width, level), h = lvl(t.height, level),
               d = t.textureType == MTLTextureType3D ? lvl(t.depth, level) : 1;
    uploado(t, slice, level, MTLOriginMake(0, 0, 0), MTLSizeMake(w, h, d), p, w * bpp, w * h * bpp, MTLBlitOptionNone);
}
static id<MTLSamplerState> mksampler(MTLSamplerMinMagFilter f, MTLSamplerMipFilter mf, MTLSamplerAddressMode am)
{
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = f;
    sd.mipFilter = mf;
    sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = am;
    id<MTLSamplerState> s = [gDev newSamplerStateWithDescriptor:sd];
    CHECK(s, "newSamplerStateWithDescriptor returned nil");
    return s;
}

// ------------------------------------------------------------------ compute: scalar types
static int t_half_math(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const half *a [[buffer(0)]], device const half *b [[buffer(1)]],
                      device const float *f [[buffer(2)]], device half *o [[buffer(3)]], device half4 *o4 [[buffer(4)]],
                      device float *of [[buffer(5)]], uint i [[thread_position_in_grid]]) {
            half x = a[i], y = b[i];
            o[i * 6 + 0] = fma(x, y, 0.5h);
            o[i * 6 + 1] = mix(x, y, 0.25h);
            o[i * 6 + 2] = sqrt(abs(x));
            o[i * 6 + 3] = exp(y);
            o[i * 6 + 4] = half(f[i]);
            o[i * 6 + 5] = x * y + x / (abs(y) + 1.0h);
            of[i] = float(x) * float(y);
            o4[i] = half4(x, y, x + y, x - y) * 2.0h + half4(1.0h);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> A = sbuf(n * 2), Bb = sbuf(n * 2), F = sbuf(n * 4), O = sbufv(n * 12, 0xff), O4 = sbufv(n * 8, 0xff),
                  Of = sbuf(n * 4);
    uint16_t *a = A.contents, *b = Bb.contents;
    float *f = F.contents;
    for (NSUInteger i = 0; i < n; i++) {
        a[i] = f2h(frand(-4, 4));
        b[i] = f2h(frand(-2, 2));
        f[i] = frand(-1000, 1000);
    }
    float sp[] = { 65504.0f, 65520.0f, 1e-6f, -0.0f, 65519.0f, 0.1f, 1.0f / 3.0f, -2.5e-5f };
    memcpy(f, sp, sizeof sp);
    run1d(ps, @[ A, Bb, F, O, O4, Of ], n, 64);
    const uint16_t *o = O.contents, *o4 = O4.contents;
    const float *of = Of.contents;
    static const char *nm[] = { "fma", "mix", "sqrt", "exp", "cvt", "mul+div" };
    int cvt_ulp1 = 0;
    for (NSUInteger i = 0; i < n; i++) {
        float x = h2f(a[i]), y = h2f(b[i]);
        double ref[6] = { x * y + 0.5, x + (y - x) * 0.25, sqrt(fabs(x)), exp(y), h2f(f2h(f[i])), x * y + x / (fabs(y) + 1.0) };
        double rel[6] = { 4e-3, 4e-3, 6e-3, 8e-3, 0, 8e-3 };
        for (int j = 0; j < 6; j++) {
            float got = h2f(o[i * 6 + j]);
            if (j == 4) {
                uint16_t want = f2h(f[i]);
                if (o[i * 6 + 4] != want) {
                    int d = abs((int)(o[i * 6 + 4] & 0x7fff) - (int)(want & 0x7fff));
                    CHECK(d <= 1 && (o[i * 6 + 4] & 0x8000) == (want & 0x8000),
                          "half(float) i=%lu f=%.9g expected bits %#06x got %#06x", (unsigned long)i, f[i], want,
                          o[i * 6 + 4]);
                    cvt_ulp1++;
                }
                continue;
            }
            CHECK(fnear(got, ref[j], rel[j], rel[j]), "%s i=%lu x=%g y=%g expected %g got %g", nm[j], (unsigned long)i, x,
                  y, ref[j], got);
        }
        CHECK(of[i] == x * y, "float(x)*float(y) i=%lu expected %g got %g", (unsigned long)i, x * y, of[i]);
        double r4[4] = { x * 2.0 + 1, y * 2.0 + 1, (double)h2f(f2h(x + y)) * 2 + 1, (double)h2f(f2h(x - y)) * 2 + 1 };
        for (int j = 0; j < 4; j++)
            CHECK(fnear(h2f(o4[i * 4 + j]), r4[j], 4e-3, 4e-3), "half4 lane %d i=%lu expected %g got %g", j,
                  (unsigned long)i, r4[j], h2f(o4[i * 4 + j]));
    }
    return okf("%lu elements, fma/mix/sqrt/exp/half4/cvt ok (%d float->half conversions off by 1 ulp)", (unsigned long)n,
               cvt_ulp1);
}

static int t_int8_16(void)
{
    const NSUInteger n = 8192;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const short *s [[buffer(0)]], device const ushort *us [[buffer(1)]],
                      device const char *c [[buffer(2)]], device const uchar *uc [[buffer(3)]],
                      device const bool *bl [[buffer(4)]], device short *os [[buffer(5)]], device ushort *ous [[buffer(6)]],
                      device char *oc [[buffer(7)]], device uchar *ouc [[buffer(8)]], device bool *ob [[buffer(9)]],
                      uint i [[thread_position_in_grid]]) {
            os[2 * i] = short(s[i] * 3 - 7);
            os[2 * i + 1] = short(s[i] >> 3);
            ous[2 * i] = ushort(uint(us[i]) * uint(us[i]) + 1u);
            ous[2 * i + 1] = ushort(us[i] / ushort(7) + (us[i] ^ ushort(0x5a5a)));
            oc[2 * i] = char(c[i] / 3 + (c[i] >> 1));
            oc[2 * i + 1] = max(c[i], char(-5));
            ouc[2 * i] = uchar(uc[i] + 200);
            ouc[2 * i + 1] = bl[i] ? uchar(1) : uchar(2);
            ob[i] = (s[i] < 0) != (c[i] > 10);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> S = sbuf(n * 2), US = sbuf(n * 2), C = sbuf(n), UC = sbuf(n), BL = sbuf(n), OS = sbufv(n * 4, 0xee),
                  OUS = sbufv(n * 4, 0xee), OC = sbufv(n * 2, 0xee), OUC = sbufv(n * 2, 0xee), OB = sbufv(n, 0xee);
    int16_t *s = S.contents;
    uint16_t *us = US.contents;
    int8_t *c = C.contents;
    uint8_t *uc = UC.contents, *bl = BL.contents;
    for (NSUInteger i = 0; i < n; i++) {
        s[i] = (int16_t)rnd();
        us[i] = (uint16_t)rnd();
        c[i] = (int8_t)rnd();
        uc[i] = (uint8_t)rnd();
        bl[i] = rnd() & 1;
    }
    run1d(ps, @[ S, US, C, UC, BL, OS, OUS, OC, OUC, OB ], n, 64);
    const int16_t *os = OS.contents;
    const uint16_t *ous = OUS.contents;
    const int8_t *oc = OC.contents;
    const uint8_t *ouc = OUC.contents, *ob = OB.contents;
    for (NSUInteger i = 0; i < n; i++) {
        int16_t e0 = (int16_t)(s[i] * 3 - 7), e1 = (int16_t)(s[i] >> 3);
        uint16_t u0 = (uint16_t)((uint32_t)us[i] * us[i] + 1u), u1 = (uint16_t)(us[i] / 7 + (us[i] ^ 0x5a5a));
        int8_t c0 = (int8_t)(c[i] / 3 + (c[i] >> 1)), c1 = c[i] > -5 ? c[i] : -5;
        uint8_t uc0 = (uint8_t)(uc[i] + 200), uc1 = bl[i] ? 1 : 2, b0 = (s[i] < 0) != (c[i] > 10);
        CHECK(os[2 * i] == e0 && os[2 * i + 1] == e1, "short i=%lu s=%d expected %d,%d got %d,%d", (unsigned long)i, s[i], e0,
              e1, os[2 * i], os[2 * i + 1]);
        CHECK(ous[2 * i] == u0 && ous[2 * i + 1] == u1, "ushort i=%lu us=%u expected %u,%u got %u,%u", (unsigned long)i,
              us[i], u0, u1, ous[2 * i], ous[2 * i + 1]);
        CHECK(oc[2 * i] == c0 && oc[2 * i + 1] == c1, "char i=%lu c=%d expected %d,%d got %d,%d", (unsigned long)i, c[i], c0,
              c1, oc[2 * i], oc[2 * i + 1]);
        CHECK(ouc[2 * i] == uc0 && ouc[2 * i + 1] == uc1, "uchar/bool-in i=%lu expected %u,%u got %u,%u", (unsigned long)i,
              uc0, uc1, ouc[2 * i], ouc[2 * i + 1]);
        CHECK(ob[i] == b0, "bool-out i=%lu expected %u got %u", (unsigned long)i, b0, ob[i]);
    }
    return okf("%lu elements short/ushort/char/uchar/bool ok", (unsigned long)n);
}

static int t_int64(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const long *l [[buffer(0)]], device const ulong *u [[buffer(1)]], device long *ol [[buffer(2)]],
                      device ulong *ou [[buffer(3)]], uint i [[thread_position_in_grid]]) {
            long a = l[i];
            ulong b = u[i];
            long h = -a / 2;
            ol[i * 5 + 0] = a * 1000003L - (a >> 3);
            ol[i * 5 + 1] = a / 7 - a % 13;
            ol[i * 5 + 2] = (a > h ? a : h) + long(i) * 0x100000000L;
            ol[i * 5 + 3] = long(int(a));
            ol[i * 5 + 4] = long(uint(b >> 32));
            ou[i * 4 + 0] = (b * 0x9E3779B97F4A7C15UL) ^ (b >> 17);
            ou[i * 4 + 1] = b / 1000000007UL + b % 977UL;
            ou[i * 4 + 2] = (b << (i % 64u)) | (b >> ((64u - i % 64u) % 64u));
            ou[i * 4 + 3] = ulong(float(b >> 40)) + ulong(a < 0 ? 1 : 0);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> L = sbuf(n * 8), U = sbuf(n * 8), OL = sbufv(n * 40, 0xee), OU = sbufv(n * 32, 0xee);
    int64_t *a = L.contents;
    uint64_t *b = U.contents;
    for (NSUInteger i = 0; i < n; i++) {
        a[i] = (int64_t)(((uint64_t)rnd() << 32) | rnd()) >> (rnd() % 40);
        if (a[i] == INT64_MIN)
            a[i] = 1;
        b[i] = (((uint64_t)rnd() << 32) | rnd()) >> (rnd() % 8);
    }
    run1d(ps, @[ L, U, OL, OU ], n, 64);
    const int64_t *ol = OL.contents;
    const uint64_t *ou = OU.contents;
    for (NSUInteger i = 0; i < n; i++) {
        int64_t x = a[i], h = -x / 2;
        uint64_t y = b[i];
        unsigned sh = i % 64;
        int64_t el[5] = { (int64_t)((uint64_t)x * 1000003ull - (uint64_t)(x >> 3)), x / 7 - x % 13,
                          (int64_t)((uint64_t)(x > h ? x : h) + (uint64_t)i * 0x100000000ull), (int64_t)(int32_t)x,
                          (int64_t)(uint32_t)(y >> 32) };
        uint64_t eu[4] = { (y * 0x9E3779B97F4A7C15ull) ^ (y >> 17), y / 1000000007ull + y % 977ull,
                           (y << sh) | (y >> ((64 - sh) % 64)), (uint64_t)(float)(y >> 40) + (x < 0) };
        static const char *ln[] = { "mul/sar", "sdiv/srem", "cmp/select+mul", "long(int(a)) trunc+sext",
                                    "long(uint(b>>32)) zext" };
        for (int j = 0; j < 5; j++)
            CHECK(ol[i * 5 + j] == el[j], "long %s i=%lu a=%lld b=%#llx expected %lld got %lld", ln[j], (unsigned long)i,
                  (long long)x, (unsigned long long)y, (long long)el[j], (long long)ol[i * 5 + j]);
        static const char *un[] = { "mul/xor/shr", "udiv/urem", "variable shl/shr", "u64<->float" };
        for (int j = 0; j < 4; j++) {
            CHECK(ou[i * 4 + j] == eu[j], "ulong %s i=%lu b=%#llx expected %#llx got %#llx", un[j], (unsigned long)i,
                  (unsigned long long)y, (unsigned long long)eu[j], (unsigned long long)ou[i * 4 + j]);
        }
    }
    return okf("%lu elements long/ulong mul/div/rem/shift/convert ok", (unsigned long)n);
}

static int t_int_builtins(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const uint *a [[buffer(0)]], device const uint *b [[buffer(1)]], device uint *o [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
            uint x = a[i], y = b[i];
            device uint *r = o + i * 12;
            r[0] = popcount(x);
            r[1] = clz(x);
            r[2] = ctz(x);
            r[3] = mulhi(x, y);
            r[4] = rotate(x, y & 31u);
            r[5] = extract_bits(x, y & 15u, 8u);
            r[6] = reverse_bits(x);
            r[7] = absdiff(int(x), int(y));
            r[8] = addsat(x, y);
            r[9] = uint(min(int(x), int(y)));
            r[10] = select(x, y, (x & 1u) != 0u);
            r[11] = x / max(y & 0xffu, 1u) + x % max(y & 0xfffu, 1u);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> A = sbuf(n * 4), Bb = sbuf(n * 4), O = sbufv(n * 48, 0xee);
    uint32_t *a = A.contents, *b = Bb.contents;
    for (NSUInteger i = 0; i < n; i++) {
        a[i] = rnd() >> (rnd() % 32);
        b[i] = rnd();
    }
    a[0] = 0;
    a[1] = 0xffffffffu;
    b[1] = 0xffffffffu;
    run1d(ps, @[ A, Bb, O ], n, 64);
    const uint32_t *o = O.contents;
    static const char *nm[] = { "popcount", "clz", "ctz", "mulhi", "rotate", "extract_bits", "reverse_bits", "absdiff",
                                "addsat", "min(int)", "select", "udiv/urem" };
    for (NSUInteger i = 0; i < n; i++) {
        uint32_t x = a[i], y = b[i], rv = 0, rs = y & 31;
        for (int k = 0; k < 32; k++)
            rv |= ((x >> k) & 1u) << (31 - k);
        int64_t ad = (int64_t)(int32_t)x - (int64_t)(int32_t)y;
        uint64_t as = (uint64_t)x + y;
        uint32_t e[12] = { (uint32_t)__builtin_popcount(x), x ? (uint32_t)__builtin_clz(x) : 32,
                           x ? (uint32_t)__builtin_ctz(x) : 32, (uint32_t)(((uint64_t)x * y) >> 32),
                           rs ? (x << rs) | (x >> (32 - rs)) : x, (x >> (y & 15)) & 0xff, rv,
                           (uint32_t)(ad < 0 ? -ad : ad), as > 0xffffffffu ? 0xffffffffu : (uint32_t)as,
                           (uint32_t)((int32_t)x < (int32_t)y ? (int32_t)x : (int32_t)y), (x & 1) ? y : x,
                           x / ((y & 0xff) ? (y & 0xff) : 1) + x % ((y & 0xfff) ? (y & 0xfff) : 1) };
        for (int j = 0; j < 12; j++)
            CHECK(o[i * 12 + j] == e[j], "%s i=%lu x=%#x y=%#x expected %#x got %#x", nm[j], (unsigned long)i, x, y, e[j],
                  o[i * 12 + j]);
    }
    return okf("%lu elements x 12 integer builtins ok", (unsigned long)n);
}

static int t_float_builtins(void)
{
    const NSUInteger n = 4096;
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.fastMathEnabled = NO;
    id<MTLLibrary> l = mklibo(MSL(
        kernel void k(device const float *a [[buffer(0)]], device const float *b [[buffer(1)]], device float *o [[buffer(2)]],
                      device int *oi [[buffer(3)]], uint i [[thread_position_in_grid]]) {
            float x = a[i], y = b[i];
            device float *r = o + i * 14;
            r[0] = floor(x);
            r[1] = ceil(x);
            r[2] = round(x);
            r[3] = trunc(x);
            r[4] = rint(x);
            r[5] = fract(x);
            r[6] = fabs(x);
            r[7] = copysign(x, y);
            r[8] = fmin(x, y);
            r[9] = fmax(x, y);
            r[10] = clamp(x, -1.0f, 1.0f);
            r[11] = step(y, x);
            r[12] = smoothstep(-2.0f, 2.0f, x);
            r[13] = x / y;
            float q = x / y;
            oi[i * 4 + 0] = int(x * 100.0f);
            oi[i * 4 + 1] = as_type<int>(x);
            oi[i * 4 + 2] = (isnan(q) ? 1 : 0) | (isinf(q) ? 2 : 0) | (signbit(x) ? 4 : 0);
            oi[i * 4 + 3] = int(uint(fabs(x) * 1000.0f));
        }), co);
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> A = sbuf(n * 4), Bb = sbuf(n * 4), O = sbufv(n * 56, 0xee), OI = sbufv(n * 16, 0xee);
    float *a = A.contents, *b = Bb.contents;
    for (NSUInteger i = 0; i < n; i++) {
        a[i] = (i & 1) ? frand(-5, 5) : (float)((int)(rnd() % 41) - 20) * 0.25f;
        b[i] = (i % 7 == 0) ? 0.0f : frand(-3, 3);
    }
    a[0] = 0.0f;
    b[0] = 0.0f;
    run1d(ps, @[ A, Bb, O, OI ], n, 64);
    const float *o = O.contents;
    const int32_t *oi = OI.contents;
    static const char *nm[] = { "floor", "ceil", "round", "trunc", "rint", "fract", "fabs", "copysign", "fmin", "fmax",
                                "clamp", "step", "smoothstep", "divide" };
    for (NSUInteger i = 0; i < n; i++) {
        float x = a[i], y = b[i], t = fminf(fmaxf((x + 2.0f) / 4.0f, 0.0f), 1.0f), q = x / y;
        double e[14] = { floorf(x), ceilf(x), roundf(x), truncf(x), rintf(x), fminf(x - floorf(x), 0x1.fffffep-1f), fabsf(x),
                         copysignf(x, y), fminf(x, y), fmaxf(x, y), fminf(fmaxf(x, -1.0f), 1.0f), x < y ? 0.0f : 1.0f,
                         t * t * (3.0f - 2.0f * t), q };
        for (int j = 0; j < 14; j++)
            CHECK(fnear(o[i * 14 + j], e[j], j >= 12 ? 1e-6 : 0, j >= 12 ? 1e-6 : 0),
                  "%s i=%lu x=%.9g y=%.9g expected %.9g got %.9g", nm[j], (unsigned long)i, x, y, e[j], o[i * 14 + j]);
        int32_t xb;
        memcpy(&xb, &x, 4);
        int32_t ei[4] = { (int32_t)(x * 100.0f), xb, (isnan(q) ? 1 : 0) | (isinf(q) ? 2 : 0) | (signbit(x) ? 4 : 0),
                          (int32_t)(uint32_t)(fabsf(x) * 1000.0f) };
        static const char *im[] = { "float->int", "as_type<int>", "isnan/isinf/signbit", "float->uint" };
        for (int j = 0; j < 4; j++)
            CHECK(oi[i * 4 + j] == ei[j], "%s i=%lu x=%.9g y=%.9g expected %d got %d", im[j], (unsigned long)i, x, y, ei[j],
                  oi[i * 4 + j]);
    }
    return okf("%lu elements x 18 float builtins ok (fastMath off)", (unsigned long)n);
}

static int math_test(NSString *ns, BOOL fastmath, double rel, double ab)
{
    const NSUInteger n = 4096;
    NSString *src = MSL(
        kernel void k(device const float *x [[buffer(0)]], device const float *y [[buffer(1)]], device float *o [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
            float a = x[i], b = y[i];
            device float *r = o + i * 16;
            r[0] = NS_sin(a);
            r[1] = NS_cos(a);
            r[2] = NS_tan(b * 0.4f);
            r[3] = NS_exp(b);
            r[4] = NS_log(a);
            r[5] = NS_pow(a, b);
            r[6] = NS_atan2(b, a);
            r[7] = NS_fmod(a * 3.0f, 1.7f);
            r[8] = NS_rsqrt(a);
            r[9] = NS_sqrt(a);
            r[10] = NS_exp2(b);
            r[11] = NS_log2(a);
            r[12] = NS_asin(b / 3.1f);
            r[13] = NS_tanh(b);
            r[14] = NS_powr(a, b);
            r[15] = NS_atan(b);
        });
    src = [src stringByReplacingOccurrencesOfString:@"NS_" withString:ns];
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.fastMathEnabled = fastmath;
    id<MTLComputePipelineState> ps = mkcps(mklibo(src, co), @"k");
    id<MTLBuffer> X = sbuf(n * 4), Y = sbuf(n * 4), O = sbufv(n * 64, 0xee);
    float *x = X.contents, *y = Y.contents;
    for (NSUInteger i = 0; i < n; i++) {
        x[i] = frand(0.1f, 10.0f);
        y[i] = frand(-3.0f, 3.0f);
    }
    y[0] = 3.1f; y[1] = -3.1f;
    y[2] = nextafterf(3.1f, 0.0f); y[3] = -y[2]; // asin endpoints and their interior neighbours
    run1d(ps, @[ X, Y, O ], n, 64);
    const float *o = O.contents;
    static const char *nm[] = { "sin", "cos", "tan", "exp", "log", "pow", "atan2", "fmod", "rsqrt", "sqrt", "exp2", "log2",
                                "asin", "tanh", "powr", "atan" };
    double worst = 0, fw[16] = { 0 };
    NSUInteger fi[16] = { 0 };
    int wj = 0;
    for (NSUInteger i = 0; i < n; i++) {
        double a = x[i], b = y[i];
        double e[16] = { sin(a), cos(a), tan((double)(y[i] * 0.4f)), exp(b), log(a), pow(a, b), atan2(b, a),
                         fmodf(x[i] * 3.0f, 1.7f), 1.0 / sqrt(a), sqrt(a), exp2(b), log2(a), asin((double)(y[i] / 3.1f)),
                         tanh(b), pow(a, b), atan(b) };
        for (int j = 0; j < 16; j++) {
            double err = fabs(o[i * 16 + j] - e[j]) / (ab + rel * fabs(e[j]));
            if (isnan(o[i * 16 + j]))
                err = INFINITY;
            if (err > worst) {
                worst = err;
                wj = j;
            }
            if (err > fw[j]) {
                fw[j] = err;
                fi[j] = i;
            }
        }
    }
    if (worst > 1.0) {
        NSMutableString *m = [NSMutableString string];
        for (int j = 0; j < 16; j++)
            if (fw[j] > 1.0) {
                NSUInteger i = fi[j];
                double a = x[i], b = y[i];
                double e[16] = { sin(a), cos(a), tan((double)(y[i] * 0.4f)), exp(b), log(a), pow(a, b), atan2(b, a),
                                 fmodf(x[i] * 3.0f, 1.7f), 1.0 / sqrt(a), sqrt(a), exp2(b), log2(a),
                                 asin((double)(y[i] / 3.1f)), tanh(b), pow(a, b), atan(b) };
                [m appendFormat:@"%s%s worst %.1fx tol (a=%.7g b=%.7g want %.9g got %.9g, rel err %.2g); ", ns.UTF8String,
                                nm[j], fw[j], a, b, e[j], o[i * 16 + j], fabs(o[i * 16 + j] - e[j]) / fmax(fabs(e[j]), 1e-30)];
            }
        failf("out of tolerance (rel %g abs %g): %s", rel, ab, m.UTF8String);
    }
    return okf("%lu x 16 functions within tol (rel %g abs %g); worst %.2f of tol in %s", (unsigned long)n, rel, ab, worst,
               nm[wj]);
}
static int t_math_precise(void) { return math_test(@"precise::", YES, 1e-5, 1e-6); }
static int t_math_fast(void) { return math_test(@"fast::", YES, 3e-3, 3e-3); }
static int t_math_default(void) { return math_test(@"", YES, 3e-3, 3e-3); }
static int t_math_fastmath_off(void) { return math_test(@"", NO, 1e-5, 1e-6); }

static int t_vector_matrix(void)
{
    const NSUInteger n = 1024;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const float4x4 *m [[buffer(0)]], device const float4 *v [[buffer(1)]],
                      device const float3x3 *m3 [[buffer(2)]], device float4 *o [[buffer(3)]],
                      uint i [[thread_position_in_grid]]) {
            float4 x = v[i];
            float4 a = m[0] * x;
            o[i * 8 + 0] = a;
            o[i * 8 + 1] = x * m[0];
            o[i * 8 + 2] = float4(m3[0] * x.xyz, 0.0f);
            o[i * 8 + 3] = float4(cross(x.xyz, float3(1.0f, 2.0f, 3.0f)), dot(x, a));
            o[i * 8 + 4] = float4(normalize(x.xyz + 0.1f), length(x));
            o[i * 8 + 5] = transpose(m[0])[1] + x.wzyx;
            o[i * 8 + 6] = unpack_unorm4x8_to_float(pack_float_to_unorm4x8(clamp(x * 0.1f + 0.5f, 0.0f, 1.0f)));
            o[i * 8 + 7] = (m[0] * transpose(m[0]))[2];
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    float M[16], M3[12] = { 0 };
    for (int j = 0; j < 16; j++)
        M[j] = frand(-1, 1);
    for (int c = 0; c < 3; c++)
        for (int r = 0; r < 3; r++)
            M3[c * 4 + r] = frand(-1, 1);
    id<MTLBuffer> Mb = sbufd(M, sizeof M), M3b = sbufd(M3, sizeof M3), V = sbuf(n * 16), O = sbufv(n * 128, 0xee);
    float *v = V.contents;
    for (NSUInteger i = 0; i < n * 4; i++)
        v[i] = frand(-2, 2);
    run1d(ps, @[ Mb, V, M3b, O ], n, 64);
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        const float *x = v + i * 4;
        double e[8][4] = { { 0 } };
        for (int r = 0; r < 4; r++)
            for (int c = 0; c < 4; c++) {
                e[0][r] += M[c * 4 + r] * x[c];
                e[1][c] += x[r] * M[c * 4 + r];
            }
        for (int r = 0; r < 3; r++)
            for (int c = 0; c < 3; c++)
                e[2][r] += M3[c * 4 + r] * x[c];
        e[3][0] = x[1] * 3 - x[2] * 2;
        e[3][1] = x[2] * 1 - x[0] * 3;
        e[3][2] = x[0] * 2 - x[1] * 1;
        e[3][3] = x[0] * e[0][0] + x[1] * e[0][1] + x[2] * e[0][2] + x[3] * e[0][3];
        double nx = x[0] + 0.1, ny = x[1] + 0.1, nz = x[2] + 0.1, nl = sqrt(nx * nx + ny * ny + nz * nz);
        e[4][0] = nx / nl;
        e[4][1] = ny / nl;
        e[4][2] = nz / nl;
        e[4][3] = sqrt(x[0] * x[0] + x[1] * x[1] + x[2] * x[2] + x[3] * x[3]);
        for (int c = 0; c < 4; c++)
            e[5][c] = M[c * 4 + 1] + x[3 - c];
        for (int c = 0; c < 4; c++) {
            float t = fminf(fmaxf(x[c] * 0.1f + 0.5f, 0), 1);
            e[6][c] = rintf(t * 255.0f) / 255.0;
        }
        for (int r = 0; r < 4; r++)
            for (int k = 0; k < 4; k++)
                e[7][r] += M[k * 4 + r] * M[k * 4 + 2];
        static const char *nm[] = { "m*v", "v*m", "float3x3*v", "cross/dot", "normalize/length", "transpose+swizzle",
                                    "pack/unpack_unorm4x8", "m*transpose(m)" };
        for (int j = 0; j < 8; j++)
            for (int c = 0; c < 4; c++) {
                double tol = j == 6 ? 0.0045 : 2e-4;
                CHECK(fnear(o[i * 32 + j * 4 + c], e[j][c], 1e-4, tol), "%s i=%lu comp %d expected %g got %g", nm[j],
                      (unsigned long)i, c, e[j][c], o[i * 32 + j * 4 + c]);
            }
    }
    return okf("%lu x 8 vector/matrix ops ok", (unsigned long)n);
}

static int t_control_flow(void)
{
    const NSUInteger n = 8192;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const uint *in [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            uint x = in[i], steps = 0u;
            while (x != 1u && steps < 1000u) {
                x = (x & 1u) ? 3u * x + 1u : x / 2u;
                steps++;
            }
            uint acc = 0u;
            for (uint j = 0u; j < (in[i] & 31u); j++) {
                if (j % 3u == 0u)
                    continue;
                if (acc > 5000u)
                    break;
                for (uint q = 0u; q < j; q++)
                    acc += q ^ j;
            }
            uint s;
            switch (in[i] % 5u) {
            case 0u: s = 10u; break;
            case 1u: s = acc; break;
            case 2u: s = steps * 2u; break;
            case 3u: s = 7u; break;
            default: s = 99u + (in[i] & 3u); break;
            }
            o[i * 3] = steps;
            o[i * 3 + 1] = acc;
            o[i * 3 + 2] = s;
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n * 12, 0xee);
    uint32_t *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = 1 + rnd() % 100000;
    run1d(ps, @[ I, O ], n, 64);
    const uint32_t *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        uint32_t x = in[i], steps = 0, acc = 0, s;
        while (x != 1 && steps < 1000) {
            x = (x & 1) ? 3 * x + 1 : x / 2;
            steps++;
        }
        for (uint32_t j = 0; j < (in[i] & 31); j++) {
            if (j % 3 == 0)
                continue;
            if (acc > 5000)
                break;
            for (uint32_t q = 0; q < j; q++)
                acc += q ^ j;
        }
        switch (in[i] % 5) {
        case 0: s = 10; break;
        case 1: s = acc; break;
        case 2: s = steps * 2; break;
        case 3: s = 7; break;
        default: s = 99 + (in[i] & 3); break;
        }
        CHECK(o[i * 3] == steps && o[i * 3 + 1] == acc && o[i * 3 + 2] == s,
              "i=%lu in=%u expected steps=%u acc=%u switch=%u got %u,%u,%u", (unsigned long)i, in[i], steps, acc, s, o[i * 3],
              o[i * 3 + 1], o[i * 3 + 2]);
    }
    return okf("%lu threads: data-dependent while/for/continue/break/switch ok", (unsigned long)n);
}

static int t_private_array(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        struct Pair { float a; uint b; };
        kernel void k(device const uint *in [[buffer(0)]], device float *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            float arr[64];
            Pair pr[8];
            uint seed = in[i];
            for (uint j = 0u; j < 64u; j++) {
                seed = seed * 1664525u + 1013904223u;
                arr[j] = float(seed >> 16) * (1.0f / 65536.0f);
            }
            for (uint j = 0u; j < 8u; j++) {
                pr[j].a = arr[(seed >> j) & 63u];
                pr[j].b = seed ^ j;
            }
            float acc = 0.0f;
            for (uint j = 0u; j < 16u; j++) {
                uint q = (in[i] * (j + 1u)) & 63u;
                acc += arr[q] * float(j);
                arr[(q + 7u) & 63u] = acc;
            }
            Pair p = pr[in[i] & 7u];
            o[i] = acc + p.a + float(p.b & 255u);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n * 4, 0xee);
    uint32_t *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = rnd();
    run1d(ps, @[ I, O ], n, 64);
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        float arr[64], pa[8];
        uint32_t pb[8], seed = in[i];
        for (int j = 0; j < 64; j++) {
            seed = seed * 1664525u + 1013904223u;
            arr[j] = (float)(seed >> 16) * (1.0f / 65536.0f);
        }
        for (int j = 0; j < 8; j++) {
            pa[j] = arr[(seed >> j) & 63];
            pb[j] = seed ^ (uint32_t)j;
        }
        float acc = 0;
        for (uint32_t j = 0; j < 16; j++) {
            uint32_t q = (in[i] * (j + 1)) & 63;
            acc += arr[q] * (float)j;
            arr[(q + 7) & 63] = acc;
        }
        float e = acc + pa[in[i] & 7] + (float)(pb[in[i] & 7] & 255);
        CHECK(fnear(o[i], e, 1e-5, 1e-5), "i=%lu expected %.9g got %.9g", (unsigned long)i, e, o[i]);
    }
    return okf("%lu threads: dynamically indexed private float[64] + struct array ok", (unsigned long)n);
}

// ------------------------------------------------------------------ threadgroup memory
static int tg_reduce(NSUInteger tgs, BOOL stat)
{
    const NSUInteger n = 65536;
    id<MTLLibrary> l = mklib(MSL(
        kernel void red_dyn(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]],
                            threadgroup uint *sh [[threadgroup(0)]], uint tid [[thread_index_in_threadgroup]],
                            uint tg [[threadgroup_position_in_grid]], uint n [[threads_per_threadgroup]],
                            uint gid [[thread_position_in_grid]]) {
            sh[tid] = in[gid];
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (uint s = n / 2u; s > 0u; s >>= 1) {
                if (tid < s)
                    sh[tid] += sh[tid + s];
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
            if (tid == 0u)
                out[tg] = sh[0];
        }
        kernel void red_static(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]],
                               uint tid [[thread_index_in_threadgroup]], uint tg [[threadgroup_position_in_grid]],
                               uint n [[threads_per_threadgroup]], uint gid [[thread_position_in_grid]]) {
            threadgroup uint sh[1024];
            sh[tid] = in[gid];
            threadgroup_barrier(mem_flags::mem_threadgroup);
            for (uint s = n / 2u; s > 0u; s >>= 1) {
                if (tid < s)
                    sh[tid] += sh[tid + s];
                threadgroup_barrier(mem_flags::mem_threadgroup);
            }
            if (tid == 0u)
                out[tg] = sh[0];
        }));
    id<MTLComputePipelineState> ps = mkcps(l, stat ? @"red_static" : @"red_dyn");
    if (ps.maxTotalThreadsPerThreadgroup < tgs)
        skipf("pipeline maxTotalThreadsPerThreadgroup=%lu < %lu (device max %lu)",
              (unsigned long)ps.maxTotalThreadsPerThreadgroup, (unsigned long)tgs,
              (unsigned long)gDev.maxThreadsPerThreadgroup.width);
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n / tgs * 4, 0xee);
    uint32_t *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = rnd() % 1000;
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:I offset:0 atIndex:0];
        [e setBuffer:O offset:0 atIndex:1];
        if (!stat)
            [e setThreadgroupMemoryLength:tgs * 4 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(n / tgs, 1, 1) threadsPerThreadgroup:MTLSizeMake(tgs, 1, 1)];
    });
    const uint32_t *o = O.contents;
    for (NSUInteger g = 0; g < n / tgs; g++) {
        uint32_t s = 0;
        for (NSUInteger j = 0; j < tgs; j++)
            s += in[g * tgs + j];
        CHECK(o[g] == s, "threadgroup %lu sum expected %u got %u", (unsigned long)g, s, o[g]);
    }
    return okf("%lu groups of %lu (pipeline max %lu, tg mem static %lu B)", (unsigned long)(n / tgs), (unsigned long)tgs,
               (unsigned long)ps.maxTotalThreadsPerThreadgroup, (unsigned long)ps.staticThreadgroupMemoryLength);
}
static int t_tg_reduce_dyn_256(void) { return tg_reduce(256, NO); }
static int t_tg_reduce_dyn_1024(void) { return tg_reduce(1024, NO); }
static int t_tg_reduce_static_1024(void) { return tg_reduce(1024, YES); }

// ------------------------------------------------------------------ atomics
static int t_atomic_device(void)
{
    const NSUInteger n = 16384;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device atomic_uint *c [[buffer(0)]], device atomic_int *mm [[buffer(1)]], device const int *v [[buffer(2)]],
                      device uint *ret [[buffer(3)]], uint i [[thread_position_in_grid]]) {
            ret[i] = atomic_fetch_add_explicit(&c[0], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&c[1], uint(v[i] & 7), memory_order_relaxed);
            atomic_fetch_or_explicit(&c[2], 1u << (i & 31u), memory_order_relaxed);
            atomic_fetch_and_explicit(&c[3], ~(1u << (i % 31u)), memory_order_relaxed);
            atomic_fetch_xor_explicit(&c[4], uint(v[i]), memory_order_relaxed);
            atomic_fetch_sub_explicit(&c[5], 2u, memory_order_relaxed);
            atomic_exchange_explicit(&c[6], i, memory_order_relaxed);
            atomic_fetch_max_explicit(&c[7], uint(v[i]), memory_order_relaxed);
            atomic_fetch_min_explicit(&c[8], uint(v[i]), memory_order_relaxed);
            atomic_fetch_min_explicit(&mm[0], v[i], memory_order_relaxed);
            atomic_fetch_max_explicit(&mm[1], v[i], memory_order_relaxed);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> C = sbuf(64), MM = sbuf(8), V = sbuf(n * 4), R = sbufv(n * 4, 0xee);
    uint32_t *c = C.contents;
    int32_t *mm = MM.contents, *v = V.contents;
    c[3] = 0xffffffffu;
    c[5] = (uint32_t)(10 * n);
    c[8] = 0xffffffffu;
    mm[0] = INT32_MAX;
    mm[1] = INT32_MIN;
    uint32_t sum = 0, xr = 0, umax = 0, umin = 0xffffffffu;
    int32_t smin = INT32_MAX, smax = INT32_MIN;
    for (NSUInteger i = 0; i < n; i++) {
        v[i] = (int32_t)(rnd() % 2000001) - 1000000;
        sum += (uint32_t)(v[i] & 7);
        xr ^= (uint32_t)v[i];
        umax = MAX(umax, (uint32_t)v[i]);
        umin = MIN(umin, (uint32_t)v[i]);
        smin = MIN(smin, v[i]);
        smax = MAX(smax, v[i]);
    }
    run1d(ps, @[ C, MM, V, R ], n, 64);
    CHECK(c[0] == n, "fetch_add counter expected %lu got %u", (unsigned long)n, c[0]);
    CHECK(c[1] == sum, "fetch_add sum expected %u got %u", sum, c[1]);
    CHECK(c[2] == 0xffffffffu, "fetch_or expected 0xffffffff got %#x", c[2]);
    CHECK(c[3] == 0x80000000u, "fetch_and expected 0x80000000 got %#x", c[3]);
    CHECK(c[4] == xr, "fetch_xor expected %#x got %#x", xr, c[4]);
    CHECK(c[5] == (uint32_t)(8 * n), "fetch_sub expected %lu got %u", (unsigned long)(8 * n), c[5]);
    CHECK(c[6] < n, "exchange result %u out of range", c[6]);
    CHECK(c[7] == umax && c[8] == umin, "uint max/min expected %#x/%#x got %#x/%#x", umax, umin, c[7], c[8]);
    CHECK(mm[0] == smin && mm[1] == smax, "int min/max expected %d/%d got %d/%d", smin, smax, mm[0], mm[1]);
    NSMutableData *seen = [NSMutableData dataWithLength:n];
    uint8_t *sp = seen.mutableBytes;
    const uint32_t *r = R.contents;
    for (NSUInteger i = 0; i < n; i++) {
        CHECK(r[i] < n && !sp[r[i]], "fetch_add return values not a permutation: thread %lu got %u", (unsigned long)i, r[i]);
        sp[r[i]] = 1;
    }
    return okf("%lu threads: add/sub/or/and/xor/xchg/min/max (uint+int) ok, returns unique", (unsigned long)n);
}

static int t_atomic_cas(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device atomic_uint *a [[buffer(0)]], device atomic_uint *slots [[buffer(1)]], device uint *won [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
            uint e = atomic_load_explicit(a, memory_order_relaxed);
            while (!atomic_compare_exchange_weak_explicit(a, &e, e + (i & 3u) + 1u, memory_order_relaxed,
                                                          memory_order_relaxed)) {
            }
            uint z = 0u;
            won[i] = atomic_compare_exchange_weak_explicit(&slots[i & 63u], &z, i + 1u, memory_order_relaxed,
                                                           memory_order_relaxed) ? 1u : 0u;
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> A = sbuf(4), S = sbuf(64 * 4), W = sbufv(n * 4, 0xee);
    run1d(ps, @[ A, S, W ], n, 64);
    uint32_t a = *(uint32_t *)A.contents, *s = S.contents, *w = W.contents;
    CHECK(a == n / 4 * 10, "CAS-loop sum expected %lu got %u", (unsigned long)(n / 4 * 10), a);
    for (int k = 0; k < 64; k++) {
        uint32_t winners = 0;
        for (NSUInteger i = k; i < n; i += 64)
            winners += w[i] == 1;
        CHECK(winners == 1 && s[k] >= 1 && ((s[k] - 1) & 63) == (uint32_t)k && w[s[k] - 1] == 1,
              "slot %d: %u winners, value %u", k, winners, s[k]);
    }
    return okf("CAS loop + single-winner CAS ok over %lu threads", (unsigned long)n);
}

static int t_atomic_threadgroup(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint *out [[buffer(0)]], uint tid [[thread_index_in_threadgroup]],
                      uint tg [[threadgroup_position_in_grid]]) {
            threadgroup atomic_uint c[2];
            threadgroup atomic_int ci;
            if (tid == 0u) {
                atomic_store_explicit(&c[0], 0u, memory_order_relaxed);
                atomic_store_explicit(&c[1], 0u, memory_order_relaxed);
                atomic_store_explicit(&ci, 0, memory_order_relaxed);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            atomic_fetch_add_explicit(&c[0], tid, memory_order_relaxed);
            atomic_fetch_max_explicit(&c[1], tid * 7u % 101u, memory_order_relaxed);
            atomic_fetch_min_explicit(&ci, int(tid) - 100 - int(tg), memory_order_relaxed);
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (tid == 0u) {
                out[tg * 3] = atomic_load_explicit(&c[0], memory_order_relaxed);
                out[tg * 3 + 1] = atomic_load_explicit(&c[1], memory_order_relaxed);
                out[tg * 3 + 2] = uint(atomic_load_explicit(&ci, memory_order_relaxed));
            }
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    const NSUInteger G = 64, T = 256;
    id<MTLBuffer> O = sbufv(G * 12, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:O offset:0 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(G, 1, 1) threadsPerThreadgroup:MTLSizeMake(T, 1, 1)];
    });
    const uint32_t *o = O.contents;
    for (NSUInteger g = 0; g < G; g++)
        CHECK(o[g * 3] == 32640 && o[g * 3 + 1] == 100 && (int32_t)o[g * 3 + 2] == -100 - (int32_t)g,
              "group %lu expected 32640/100/%d got %u/%u/%d", (unsigned long)g, -100 - (int)g, o[g * 3], o[g * 3 + 1],
              (int32_t)o[g * 3 + 2]);
    return okf("%lu groups x %lu threads: threadgroup atomic add/max/min ok", (unsigned long)G, (unsigned long)T);
}

static int t_atomic_float(void)
{
    if (gated() && ![gDev supportsFamily:MTLGPUFamilyMetal3])
        skipf("device does not claim MTLGPUFamilyMetal3 (atomic_float needs MSL 3.0)");
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.languageVersion = MTLLanguageVersion3_0;
    id<MTLLibrary> l = mklibo(MSL(
        kernel void k(device atomic_float *a [[buffer(0)]], device const float *v [[buffer(1)]],
                      uint i [[thread_position_in_grid]]) {
            atomic_fetch_add_explicit(&a[0], 1.0f, memory_order_relaxed);
            atomic_fetch_add_explicit(&a[1], v[i], memory_order_relaxed);
        }), co);
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    const NSUInteger n = 8192;
    id<MTLBuffer> A = sbuf(8), V = sbuf(n * 4);
    float *v = V.contents, s = 0;
    for (NSUInteger i = 0; i < n; i++)
        s += (v[i] = 0.25f * (float)(i % 4));
    run1d(ps, @[ A, V ], n, 64);
    float *a = A.contents;
    CHECK(a[0] == (float)n && a[1] == s, "atomic float add expected %g/%g got %g/%g", (float)n, s, a[0], a[1]);
    return okf("atomic_float fetch_add ok (%g, %g)", a[0], a[1]);
}

// ------------------------------------------------------------------ SIMD-group / quad
static int t_simd_ops(void)
{
    const NSUInteger n = 8192, tg = 128;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], device float *fo [[buffer(2)]],
                      uint gid [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
                      uint w [[threads_per_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]],
                      uint nsg [[simdgroups_per_threadgroup]]) {
            uint v = in[gid];
            device uint *o = out + gid * 12;
            o[0] = simd_sum(v);
            o[1] = simd_prefix_exclusive_sum(v);
            o[2] = simd_shuffle(v, ushort((lane + 3u) % w));
            o[3] = simd_shuffle_xor(v, ushort(5));
            o[4] = simd_broadcast(v, ushort(7));
            o[5] = simd_max(v);
            o[6] = simd_min(v);
            ulong bv = static_cast<simd_vote::vote_t>(simd_ballot((v & 1u) != 0u));
            o[7] = uint(bv);
            o[8] = uint(bv >> 32);
            o[9] = simd_shuffle_down(v, ushort(1));
            o[10] = (simd_any(v % 97u == 0u) ? 1u : 0u) | (simd_all(v % 2u == 0u) ? 2u : 0u) |
                    (simd_all(v < 2000000u) ? 4u : 0u);
            o[11] = lane | (w << 8) | (sg << 16) | (nsg << 24);
            fo[gid] = simd_sum(float(v & 255u) * 0.5f);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    NSUInteger w = ps.threadExecutionWidth;
    if (w == 0 || tg % w)
        failf("threadExecutionWidth %lu does not divide %lu", (unsigned long)w, (unsigned long)tg);
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n * 48, 0xee), F = sbufv(n * 4, 0xee);
    uint32_t *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = rnd() % 1000000;
    for (NSUInteger i = 0; i < n; i += 256)
        for (NSUInteger j = 0; j < 64; j++)
            in[i + j] &= ~1u;  // some all-even simdgroups
    run1d(ps, @[ I, O, F ], n, tg);
    const uint32_t *o = O.contents;
    const float *fo = F.contents;
    for (NSUInteger base = 0; base < n; base += w) {
        uint32_t sum = 0, mx = 0, mn = 0xffffffffu, anyv = 0, alle = 1;
        uint64_t bal = 0;
        float fs = 0;
        for (NSUInteger j = 0; j < w; j++) {
            uint32_t v = in[base + j];
            sum += v;
            mx = MAX(mx, v);
            mn = MIN(mn, v);
            bal |= (uint64_t)(v & 1) << j;
            anyv |= v % 97 == 0;
            alle &= v % 2 == 0;
            fs += (float)(v & 255) * 0.5f;
        }
        uint32_t pre = 0;
        for (NSUInteger j = 0; j < w; j++) {
            NSUInteger g = base + j;
            const uint32_t *r = o + g * 12;
            uint32_t e[12] = { sum, pre, in[base + (j + 3) % w], in[base + (j ^ 5)], in[base + 7], mx, mn, (uint32_t)bal,
                               (uint32_t)(bal >> 32), j + 1 < w ? in[g + 1] : r[9], anyv | (alle << 1) | 4,
                               (uint32_t)(j | (w << 8) | (((g % tg) / w) << 16) | ((tg / w) << 24)) };
            static const char *nm[] = { "simd_sum", "simd_prefix_exclusive_sum", "simd_shuffle", "simd_shuffle_xor",
                                        "simd_broadcast", "simd_max", "simd_min", "simd_ballot.lo", "simd_ballot.hi",
                                        "simd_shuffle_down", "simd_any/all", "lane|width|sg|nsg" };
            for (int k = 0; k < 12; k++)
                CHECK(r[k] == e[k], "%s thread %lu (w=%lu) expected %#x got %#x", nm[k], (unsigned long)g,
                      (unsigned long)w, e[k], r[k]);
            CHECK(fo[g] == fs, "simd_sum(float) thread %lu expected %g got %g", (unsigned long)g, fs, fo[g]);
            pre += in[g];
        }
    }
    return okf("threadExecutionWidth=%lu, 12 simd ops ok over %lu threads", (unsigned long)w, (unsigned long)n);
}

static int t_quad_ops(void)
{
    const NSUInteger n = 4096;
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint gid [[thread_position_in_grid]],
                      ushort ql [[thread_index_in_quadgroup]]) {
            uint v = in[gid];
            out[gid * 4 + 0] = quad_shuffle(v, ushort((ql + 1) & 3));
            out[gid * 4 + 1] = quad_shuffle_xor(v, ushort(2));
            out[gid * 4 + 2] = quad_broadcast(v, ushort(3));
            out[gid * 4 + 3] = ql;
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n * 16, 0xee);
    uint32_t *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = rnd();
    run1d(ps, @[ I, O ], n, 64);
    const uint32_t *o = O.contents;
    for (NSUInteger g = 0; g < n; g++) {
        NSUInteger b = g & ~3ul, q = g & 3;
        uint32_t e[4] = { in[b + ((q + 1) & 3)], in[b + (q ^ 2)], in[b + 3], (uint32_t)q };
        for (int k = 0; k < 4; k++)
            CHECK(o[g * 4 + k] == e[k], "quad op %d thread %lu expected %#x got %#x", k, (unsigned long)g, e[k], o[g * 4 + k]);
    }
    return okf("quad_shuffle/xor/broadcast + thread_index_in_quadgroup ok");
}

static int t_simdgroup_matrix(void)
{
    if (gated() && ![gDev supportsFamily:MTLGPUFamilyApple7] && ![gDev supportsFamily:MTLGPUFamilyMetal3])
        skipf("device claims neither Apple7 nor Metal3 (simdgroup_matrix)");
    id<MTLLibrary> l = mklib(@"#include <metal_stdlib>\n#include <metal_simdgroup_matrix>\nusing namespace metal;\n"
                             "kernel void k(device const float *A [[buffer(0)]], device const float *B [[buffer(1)]],\n"
                             "              device float *C [[buffer(2)]]) {\n"
                             "    simdgroup_float8x8 a, b, c;\n"
                             "    simdgroup_load(a, A, 8); simdgroup_load(b, B, 8);\n"
                             "    simdgroup_multiply(c, a, b);\n"
                             "    simdgroup_store(c, C, 8);\n"
                             "}\n");
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    float A[64], Bm[64];
    for (int i = 0; i < 64; i++) {
        A[i] = (float)((int)(rnd() % 9) - 4);
        Bm[i] = (float)((int)(rnd() % 9) - 4);
    }
    id<MTLBuffer> Ab = sbufd(A, 256), Bb = sbufd(Bm, 256), C = sbufv(256, 0xee);
    run1d(ps, @[ Ab, Bb, C ], ps.threadExecutionWidth, ps.threadExecutionWidth);
    const float *c = C.contents;
    for (int r = 0; r < 8; r++)
        for (int q = 0; q < 8; q++) {
            float e = 0;
            for (int k = 0; k < 8; k++)
                e += A[r * 8 + k] * Bm[k * 8 + q];
            CHECK(c[r * 8 + q] == e, "C[%d][%d] expected %g got %g", r, q, e, c[r * 8 + q]);
        }
    return okf("8x8 simdgroup matrix multiply ok");
}

// ------------------------------------------------------------------ dispatch geometry
static int t_grid_1d_nonuniform(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint4 *o [[buffer(0)]], uint gid [[thread_position_in_grid]],
                      uint lp [[thread_position_in_threadgroup]], uint g [[threadgroup_position_in_grid]],
                      uint tpg [[threads_per_grid]], uint tptg [[threads_per_threadgroup]]) {
            o[gid] = uint4(gid + 1u, lp, g, tpg | (tptg << 16));
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    const NSUInteger n = 1000, cap = 1024, tg = 64;
    id<MTLBuffer> O = sbufv(cap * 16, 0xee);
    run1d(ps, @[ O ], n, tg);
    const uint32_t *o = O.contents;
    for (NSUInteger i = 0; i < cap; i++) {
        const uint32_t *r = o + i * 4;
        if (i >= n) {
            CHECK(r[0] == 0xeeeeeeeeu, "thread %lu beyond grid (%lu) executed", (unsigned long)i, (unsigned long)n);
            continue;
        }
        uint32_t tptg = r[3] >> 16;
        int edge = i / tg == n / tg;
        CHECK(r[0] == i + 1 && r[1] == i % tg && r[2] == i / tg && (r[3] & 0xffff) == n &&
                  (tptg == tg || (edge && tptg == n % tg)),
              "thread %lu got gid+1=%u lp=%u g=%u tpg=%u tptg=%u", (unsigned long)i, r[0], r[1], r[2], r[3] & 0xffff, tptg);
    }
    return okf("1000 threads in tg 64 (non-uniform tail, edge tptg=%u)", o[(n - 1) * 4 + 3] >> 16);
}

static int t_grid_2d(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint4 *o [[buffer(0)]], device uint *meta [[buffer(1)]], uint2 gid [[thread_position_in_grid]],
                      uint2 lp [[thread_position_in_threadgroup]], uint2 g [[threadgroup_position_in_grid]],
                      uint2 tpg [[threads_per_grid]], uint li [[thread_index_in_threadgroup]]) {
            o[gid.y * 40u + gid.x] = uint4(gid.x | (gid.y << 16), lp.x | (lp.y << 16), g.x | (g.y << 16), li);
            if (gid.x == 0u && gid.y == 0u) {
                meta[0] = tpg.x;
                meta[1] = tpg.y;
            }
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    const NSUInteger W = 37, H = 23;
    id<MTLBuffer> O = sbufv(40 * 24 * 16, 0xee), M = sbuf(8);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:O offset:0 atIndex:0];
        [e setBuffer:M offset:0 atIndex:1];
        [e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
    });
    const uint32_t *o = O.contents, *m = M.contents;
    CHECK(m[0] == W && m[1] == H, "threads_per_grid expected %lux%lu got %ux%u", (unsigned long)W, (unsigned long)H, m[0], m[1]);
    for (NSUInteger y = 0; y < 24; y++)
        for (NSUInteger x = 0; x < 40; x++) {
            const uint32_t *r = o + (y * 40 + x) * 4;
            if (x >= W || y >= H) {
                CHECK(r[0] == 0xeeeeeeeeu, "thread (%lu,%lu) outside grid executed", (unsigned long)x, (unsigned long)y);
                continue;
            }
            // thread_index_in_threadgroup in a partial edge group: nominal (8) or actual group width
            uint32_t aw = (uint32_t)MIN((NSUInteger)8, W - x / 8 * 8);
            uint32_t e[4] = { (uint32_t)(x | (y << 16)), (uint32_t)((x % 8) | ((y % 4) << 16)),
                              (uint32_t)((x / 8) | ((y / 4) << 16)), (uint32_t)((y % 4) * 8 + x % 8) };
            if (r[3] == (y % 4) * aw + x % 8)
                e[3] = r[3];
            CHECK(!memcmp(r, e, 16), "thread (%lu,%lu) expected %#x,%#x,%#x,%u got %#x,%#x,%#x,%u", (unsigned long)x,
                  (unsigned long)y, e[0], e[1], e[2], e[3], r[0], r[1], r[2], r[3]);
        }
    return okf("37x23 grid, tg 8x4 ok");
}

static int t_grid_3d(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint4 *o [[buffer(0)]], constant uint3 &dim [[buffer(1)]], uint3 gid [[thread_position_in_grid]],
                      uint3 lp [[thread_position_in_threadgroup]], uint3 g [[threadgroup_position_in_grid]],
                      uint3 ng [[threadgroups_per_grid]], uint li [[thread_index_in_threadgroup]]) {
            o[(gid.z * dim.y + gid.y) * dim.x + gid.x] =
                uint4(gid.x | (gid.y << 8) | (gid.z << 16), lp.x | (lp.y << 8) | (lp.z << 16), g.x | (g.y << 8) | (g.z << 16),
                      li | (ng.x << 12) | (ng.y << 18) | (ng.z << 24));
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    for (int pass = 0; pass < 2; pass++) {
        // pass 0: dispatchThreads 13x7x5 tg 4x4x2 (non-uniform); pass 1: dispatchThreadgroups 3x2x2 of 4x2x2
        uint32_t dim[4] = { 13, 7, 5, 0 }, tg[3] = { 4, 4, 2 };
        if (pass) {
            dim[0] = 12, dim[1] = 4, dim[2] = 4, tg[1] = 2;
        }
        NSUInteger cnt = dim[0] * dim[1] * dim[2];
        id<MTLBuffer> O = sbufv(cnt * 16, 0xee);
        uint32_t *dimp = dim;
        compute(^(id<MTLComputeCommandEncoder> e) {
            [e setComputePipelineState:ps];
            [e setBuffer:O offset:0 atIndex:0];
            [e setBytes:dimp length:16 atIndex:1];
            if (pass)
                [e dispatchThreadgroups:MTLSizeMake(3, 2, 2) threadsPerThreadgroup:MTLSizeMake(4, 2, 2)];
            else
                [e dispatchThreads:MTLSizeMake(13, 7, 5) threadsPerThreadgroup:MTLSizeMake(4, 4, 2)];
        });
        const uint32_t *o = O.contents;
        uint32_t ng[3] = { (dim[0] + tg[0] - 1) / tg[0], (dim[1] + tg[1] - 1) / tg[1], (dim[2] + tg[2] - 1) / tg[2] };
        for (uint32_t z = 0; z < dim[2]; z++)
            for (uint32_t y = 0; y < dim[1]; y++)
                for (uint32_t x = 0; x < dim[0]; x++) {
                    const uint32_t *r = o + ((z * dim[1] + y) * dim[0] + x) * 4;
                    uint32_t lx = x % tg[0], ly = y % tg[1], lz = z % tg[2];
                    uint32_t e[4] = { x | (y << 8) | (z << 16), lx | (ly << 8) | (lz << 16),
                                      (x / tg[0]) | ((y / tg[1]) << 8) | ((z / tg[2]) << 16),
                                      ((lz * tg[1] + ly) * tg[0] + lx) | (ng[0] << 12) | (ng[1] << 18) | (ng[2] << 24) };
                    // partial edge groups may linearize with the actual group size
                    uint32_t aw = MIN(tg[0], dim[0] - x / tg[0] * tg[0]), ah = MIN(tg[1], dim[1] - y / tg[1] * tg[1]);
                    if ((r[3] & 0xfff) == (lz * ah + ly) * aw + lx)
                        e[3] = (e[3] & ~0xfffu) | (r[3] & 0xfff);
                    CHECK(!memcmp(r, e, 16), "%s thread (%u,%u,%u) expected %#x,%#x,%#x,%#x got %#x,%#x,%#x,%#x",
                          pass ? "dispatchThreadgroups" : "dispatchThreads", x, y, z, e[0], e[1], e[2], e[3], r[0], r[1],
                          r[2], r[3]);
                }
    }
    return okf("3D dispatchThreads 13x7x5/tg 4x4x2 and dispatchThreadgroups 3x2x2/tg 4x2x2 ok");
}

// ------------------------------------------------------------------ data layout / constants
static int t_struct_layout(void)
{
    id<MTLLibrary> l = mklib(MSL(
        struct Inner { float2 a; int b; };
        struct S { packed_float3 p; float s; float3 v; Inner in; uchar c; };
        kernel void k(device const S *in [[buffer(0)]], device S *out [[buffer(1)]], device uint *meta [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
            if (i == 0u) {
                meta[0] = sizeof(S);
                meta[1] = __builtin_offsetof(S, v);
                meta[2] = __builtin_offsetof(S, in);
                meta[3] = __builtin_offsetof(S, c);
                meta[4] = sizeof(Inner);
            }
            S x = in[i];
            S y;
            y.p = x.p * 2.0f;
            y.s = x.s + x.p[1];
            y.v = x.v + float3(x.p);
            y.in.a = x.in.a.yx;
            y.in.b = x.in.b + int(i);
            y.c = x.c ^ uchar(0xff);
            out[i] = y;
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    typedef struct {
        float p[3], s, v[4], a[2];
        int32_t b, pad0;
        uint8_t c, pad[15];
    } S;
    _Static_assert(sizeof(S) == 64, "S");
    const NSUInteger n = 1024;
    id<MTLBuffer> I = sbuf(n * 64), O = sbufv(n * 64, 0xee), M = sbuf(32);
    S *in = I.contents;
    for (NSUInteger i = 0; i < n; i++) {
        for (int j = 0; j < 3; j++)
            in[i].p[j] = frand(-10, 10);
        for (int j = 0; j < 4; j++)
            in[i].v[j] = frand(-10, 10);
        in[i].s = frand(-10, 10);
        in[i].a[0] = frand(-10, 10);
        in[i].a[1] = frand(-10, 10);
        in[i].b = (int32_t)rnd();
        in[i].c = (uint8_t)rnd();
    }
    run1d(ps, @[ I, O, M ], n, 64);
    const uint32_t *m = M.contents;
    CHECK(m[0] == 64 && m[1] == 16 && m[2] == 32 && m[3] == 48 && m[4] == 16,
          "layout sizeof(S)=%u off(v)=%u off(in)=%u off(c)=%u sizeof(Inner)=%u (expected 64/16/32/48/16)", m[0], m[1], m[2],
          m[3], m[4]);
    const S *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        const S *x = in + i, *y = o + i;
        int ok = y->s == x->s + x->p[1] && y->a[0] == x->a[1] && y->a[1] == x->a[0] && y->b == (int32_t)((uint32_t)x->b + i) &&
                 y->c == (uint8_t)(x->c ^ 0xff);
        for (int j = 0; j < 3; j++)
            ok &= y->p[j] == x->p[j] * 2.0f && y->v[j] == x->v[j] + x->p[j];
        CHECK(ok, "struct %lu mismatch: p=%g,%g,%g s=%g v=%g,%g,%g a=%g,%g b=%d c=%u", (unsigned long)i, y->p[0], y->p[1],
              y->p[2], y->s, y->v[0], y->v[1], y->v[2], y->a[0], y->a[1], y->b, y->c);
    }
    return okf("packed_float3/float3/nested struct layout and copy ok");
}

static int t_constant_space(void)
{
    id<MTLLibrary> l = mklib(MSL(
        constant float table[8] = { 1.5f, -2.0f, 3.25f, 4.0f, -5.5f, 6.0f, 7.75f, -8.0f };
        constant int2 itab[4] = { int2(1, 2), int2(3, 4), int2(5, 6), int2(7, 8) };
        struct P { float scale; uint mask; float4 bias; };
        kernel void k(constant float4 *coef [[buffer(0)]], constant P &p [[buffer(1)]], device float4 *o [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
            float4 c = coef[i % 16u];
            o[i] = c * p.scale + p.bias +
                   float4(table[i & 7u], table[(i >> 3) & 7u], float(itab[i & 3u].x), float(itab[(i >> 2) & 3u].y)) +
                   float(i & p.mask);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    float coef[64], table[8] = { 1.5f, -2.0f, 3.25f, 4.0f, -5.5f, 6.0f, 7.75f, -8.0f };
    int it[4][2] = { { 1, 2 }, { 3, 4 }, { 5, 6 }, { 7, 8 } };
    for (int j = 0; j < 64; j++)
        coef[j] = (float)((int)(rnd() % 200) - 100) * 0.5f;
    struct {
        float scale;
        uint32_t mask, pad[2];
        float bias[4];
    } P = { 1.5f, 0x15, { 0 }, { 1, 2, 3, 4 } };
    const NSUInteger n = 1024;
    id<MTLBuffer> C = sbufd(coef, sizeof coef), O = sbufv(n * 16, 0xee);
    run1d(ps, @[ C, D(&P, sizeof P), O ], n, 64);
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        float x[4] = { table[i & 7], table[(i >> 3) & 7], (float)it[i & 3][0], (float)it[(i >> 2) & 3][1] };
        for (int c = 0; c < 4; c++) {
            float e = coef[(i % 16) * 4 + c] * 1.5f + P.bias[c] + x[c] + (float)(i & 0x15);
            CHECK(fnear(o[i * 4 + c], e, 1e-6, 1e-5), "i=%lu comp %d expected %g got %g", (unsigned long)i, c, e, o[i * 4 + c]);
        }
    }
    return okf("constant buffer array, constant struct ref, program-scope constant arrays ok");
}

static int t_function_constants(void)
{
    id<MTLLibrary> l = mklib(MSL(
        constant int FC_MUL [[function_constant(0)]];
        constant bool FC_ADD [[function_constant(1)]];
        constant float FC_F [[function_constant(2)]];
        constant bool FC_HAS_F = is_function_constant_defined(FC_F);
        kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            uint v = i * uint(FC_MUL);
            if (FC_ADD)
                v += 1000u;
            if (FC_HAS_F)
                v += uint(FC_F);
            o[i] = v;
        }));
    struct {
        int mul;
        BOOL add;
        float f;
        BOOL hasf;
    } cfg[2] = { { 3, YES, 7.0f, YES }, { 5, NO, 0, NO } };
    for (int c = 0; c < 2; c++) {
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        int mul = cfg[c].mul;
        bool add = cfg[c].add;
        float f = cfg[c].f;
        [cv setConstantValue:&mul type:MTLDataTypeInt atIndex:0];
        [cv setConstantValue:&add type:MTLDataTypeBool atIndex:1];
        if (cfg[c].hasf)
            [cv setConstantValue:&f type:MTLDataTypeFloat atIndex:2];
        NSError *err = nil;
        id<MTLFunction> fn = [l newFunctionWithName:@"k" constantValues:cv error:&err];
        CHECK(fn, "newFunctionWithName:constantValues: (variant %d): %s", c, errstr(err).UTF8String);
        id<MTLComputePipelineState> ps = mkcpsf(fn);
        id<MTLBuffer> O = sbufv(1024 * 4, 0xee);
        run1d(ps, @[ O ], 1024, 64);
        const uint32_t *o = O.contents;
        for (uint32_t i = 0; i < 1024; i++) {
            uint32_t e = i * (uint32_t)mul + (add ? 1000 : 0) + (cfg[c].hasf ? (uint32_t)f : 0);
            CHECK(o[i] == e, "variant %d i=%u expected %u got %u", c, i, e, o[i]);
        }
    }
    return okf("two specializations (int/bool/float, defined/undefined) ok");
}

static int t_setbytes_offsets(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device const uint *a [[buffer(0)]], device uint *o [[buffer(1)]], constant uint4 &p [[buffer(2)]],
                      constant float *t [[buffer(3)]], uint i [[thread_position_in_grid]]) {
            o[i] = a[i] * p.x + p.y + i * p.z + uint(t[i & 511u]);
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLBuffer> A = sbuf(4096 * 4), O = sbufv(4096 * 4, 0xee);
    uint32_t *a = A.contents;
    for (uint32_t j = 0; j < 4096; j++)
        a[j] = j * 7 + 3;
    float t[512];
    for (int j = 0; j < 512; j++)
        t[j] = (float)j;
    uint32_t p1[4] = { 3, 100, 1, 0 }, p2[4] = { 5, 7, 2, 0 };
    float *tp = t;
    uint32_t *p1p = p1, *p2p = p2;
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:A offset:256 * 4 atIndex:0];
        [e setBuffer:O offset:128 * 4 atIndex:1];
        [e setBytes:p1p length:16 atIndex:2];
        [e setBytes:tp length:2048 atIndex:3];
        [e dispatchThreads:MTLSizeMake(256, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [e setBufferOffset:512 * 4 atIndex:0];
        [e setBufferOffset:512 * 4 atIndex:1];
        [e setBytes:p2p length:16 atIndex:2];
        [e dispatchThreads:MTLSizeMake(256, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    });
    const uint32_t *o = O.contents;
    for (uint32_t j = 0; j < 4096; j++) {
        uint32_t e = 0xeeeeeeeeu;
        if (j >= 128 && j < 384)
            e = a[256 + j - 128] * 3 + 100 + (j - 128) * 2;
        if (j >= 512 && j < 768)
            e = a[j] * 5 + 7 + (j - 512) * 3;
        CHECK(o[j] == e, "out[%u] expected %#x got %#x", j, e, o[j]);
    }
    return okf("setBuffer:offset:, setBufferOffset:, setBytes (16 B + 2 KB) ok");
}

static int t_indirect_dispatch(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void mkargs(device uint *args [[buffer(0)]]) {
            args[0] = 5u;
            args[1] = 3u;
            args[2] = 2u;
        }
        kernel void ind(device atomic_uint *cnt [[buffer(0)]], device uint *mark [[buffer(1)]],
                        uint3 g [[threadgroup_position_in_grid]], uint3 ng [[threadgroups_per_grid]],
                        uint li [[thread_index_in_threadgroup]], uint3 total [[threads_per_grid]],
                        uint3 local [[threads_per_threadgroup]]) {
            atomic_fetch_add_explicit(cnt, all(total == ng * local) ? 1u : 1000000u, memory_order_relaxed);
            if (li == 0u)
                mark[(g.z * ng.y + g.y) * ng.x + g.x] = 1u + (ng.x | (ng.y << 8) | (ng.z << 16));
        }));
    id<MTLComputePipelineState> pm = mkcps(l, @"mkargs"), pi = mkcps(l, @"ind");
    uint32_t cpuArgs[3] = { 7, 3, 1 };
    id<MTLBuffer> A1 = sbufd(cpuArgs, 12), A2 = sbufd(cpuArgs, 12), C = sbuf(8), M1 = sbufv(64 * 4, 0xee), M2 = sbufv(64 * 4, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:pi];
        [e setBuffer:C offset:0 atIndex:0];
        [e setBuffer:M1 offset:0 atIndex:1];
        [e dispatchThreadgroupsWithIndirectBuffer:A1 indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(32, 2, 1)];
        [e setComputePipelineState:pm];
        [e setBuffer:A2 offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [e setComputePipelineState:pi];
        [e setBuffer:C offset:4 atIndex:0];
        [e setBuffer:M2 offset:0 atIndex:1];
        [e dispatchThreadgroupsWithIndirectBuffer:A2 indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
    });
    const uint32_t *c = C.contents, *m1 = M1.contents, *m2 = M2.contents;
    CHECK(c[0] == 7 * 3 * 64, "CPU-written indirect args: %u threads ran, expected %u", c[0], 7 * 3 * 64);
    CHECK(c[1] == 5 * 3 * 2 * 16, "GPU-written indirect args: %u threads ran, expected %u", c[1], 5 * 3 * 2 * 16);
    for (int g = 0; g < 21; g++)
        CHECK(m1[g] == 1 + (7 | (3 << 8) | (1 << 16)), "cpu-args group %d mark %#x", g, m1[g]);
    for (int g = 0; g < 30; g++)
        CHECK(m2[g] == 1 + (5 | (3 << 8) | (2 << 16)),
              "GPU-written indirect args (5,3,2): all %u threads ran but group %d sees [[threadgroups_per_grid]]=(%u,%u,%u)",
              c[1], g, (m2[g] - 1) & 0xff, ((m2[g] - 1) >> 8) & 0xff, ((m2[g] - 1) >> 16) & 0xff);
    return okf("dispatchThreadgroupsWithIndirectBuffer with CPU- and GPU-written args ok");
}

// ------------------------------------------------------------------ argument buffers
static int t_argbuf_encoder(void)
{
    id<MTLLibrary> l = mklib(MSL(
        struct Args {
            device const float *in [[id(0)]];
            device float *out [[id(1)]];
            texture2d<float> tex [[id(2)]];
            constant float *k [[id(3)]];
            sampler smp [[id(4)]];
        };
        kernel void ab1(constant Args &args [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            uint x = i % 16u, y = i / 16u;
            float s = args.tex.sample(args.smp, (float2(x, y) + 0.5f) / 16.0f, level(0.0f)).x;
            args.out[i] = args.in[i] * args.k[0] + args.tex.read(uint2(x, y)).x + 2.0f * s;
        }));
    id<MTLFunction> fn = mkfn(l, @"ab1");
    id<MTLComputePipelineState> ps = mkcpsf(fn);
    id<MTLArgumentEncoder> enc = [fn newArgumentEncoderWithBufferIndex:0];
    CHECK(enc, "newArgumentEncoderWithBufferIndex returned nil");
    const NSUInteger n = 256;
    id<MTLBuffer> AB = sbuf(MAX(enc.encodedLength, 16)), I = sbuf(n * 4), O = sbufv(n * 4, 0xee);
    float k = 3.0f, tv[256];
    id<MTLBuffer> K = sbufd(&k, 4);
    float *in = I.contents;
    for (NSUInteger i = 0; i < n; i++) {
        in[i] = frand(-10, 10);
        tv[i] = (float)i * 0.5f;
    }
    id<MTLTexture> tex = newtex(td2d(MTLPixelFormatR32Float, 16, 16, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(tex, 0, 0, tv, 4);
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> smp = [gDev newSamplerStateWithDescriptor:sd];
    CHECK(smp, "sampler with supportArgumentBuffers returned nil");
    [enc setArgumentBuffer:AB offset:0];
    [enc setBuffer:I offset:0 atIndex:0];
    [enc setBuffer:O offset:0 atIndex:1];
    [enc setTexture:tex atIndex:2];
    [enc setBuffer:K offset:0 atIndex:3];
    [enc setSamplerState:smp atIndex:4];
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:AB offset:0 atIndex:0];
        [e useResource:I usage:MTLResourceUsageRead];
        [e useResource:O usage:MTLResourceUsageWrite];
        [e useResource:K usage:MTLResourceUsageRead];
        [e useResource:tex usage:MTLResourceUsageRead | MTLResourceUsageSample];
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    });
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        float e = in[i] * 3.0f + tv[i] * 3.0f;
        CHECK(fnear(o[i], e, 1e-5, 1e-5), "i=%lu expected %g got %g", (unsigned long)i, e, o[i]);
    }
    return okf("MTLArgumentEncoder (encodedLength %lu): buffers+texture+constant+sampler ok", (unsigned long)enc.encodedLength);
}

static int t_argbuf_tier2_encoder(void)
{
    if (gDev.argumentBuffersSupport < MTLArgumentBuffersTier2)
        skipf("argumentBuffersSupport=Tier%lu", (unsigned long)gDev.argumentBuffersSupport + 1);
    id<MTLLibrary> l = mklib(MSL(
        struct A2 {
            array<device float *, 4> outs [[id(0)]];
            array<texture2d<float>, 4> texs [[id(4)]];
            device const float *in [[id(8)]];
        };
        kernel void ab2(device A2 &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            uint s = i & 3u, j = i >> 2;
            a.outs[s][j] = a.in[i] * 2.0f + a.texs[s].read(uint2(j % 8u, 0u)).x;
        }));
    id<MTLFunction> fn = mkfn(l, @"ab2");
    id<MTLComputePipelineState> ps = mkcpsf(fn);
    id<MTLArgumentEncoder> enc = [fn newArgumentEncoderWithBufferIndex:0];
    CHECK(enc, "newArgumentEncoderWithBufferIndex returned nil");
    const NSUInteger n = 64;
    id<MTLBuffer> AB = sbuf(enc.encodedLength), I = sbuf(n * 4);
    float *in = I.contents;
    for (NSUInteger i = 0; i < n; i++)
        in[i] = frand(-10, 10);
    NSMutableArray *outs = [NSMutableArray array], *texs = [NSMutableArray array];
    [enc setArgumentBuffer:AB offset:0];
    for (int s = 0; s < 4; s++) {
        id<MTLBuffer> o = sbufv(16 * 4, 0xee);
        float tv[8];
        for (int x = 0; x < 8; x++)
            tv[x] = (float)(s * 100 + x);
        id<MTLTexture> t = newtex(td2d(MTLPixelFormatR32Float, 8, 1, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
        upload(t, 0, 0, tv, 4);
        [outs addObject:o];
        [texs addObject:t];
        [enc setBuffer:o offset:0 atIndex:s];
        [enc setTexture:t atIndex:4 + s];
    }
    [enc setBuffer:I offset:0 atIndex:8];
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:AB offset:0 atIndex:0];
        [e useResource:I usage:MTLResourceUsageRead];
        for (int s = 0; s < 4; s++) {
            [e useResource:outs[s] usage:MTLResourceUsageWrite];
            [e useResource:texs[s] usage:MTLResourceUsageRead];
        }
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    });
    for (NSUInteger i = 0; i < n; i++) {
        NSUInteger s = i & 3, j = i >> 2;
        float got = ((float *)[outs[s] contents])[j], e = in[i] * 2.0f + (float)(s * 100 + j % 8);
        CHECK(fnear(got, e, 1e-6, 1e-5), "i=%lu (buf %lu idx %lu) expected %g got %g", (unsigned long)i, (unsigned long)s,
              (unsigned long)j, e, got);
    }
    return okf("Tier2: dynamically indexed buffer[4] + texture[4] arrays in arg buffer ok");
}

static int t_argbuf_metal3_gpuaddress(void)
{
    if (gated() && (gDev.argumentBuffersSupport < MTLArgumentBuffersTier2 || ![gDev supportsFamily:MTLGPUFamilyMetal3]))
        skipf("needs Tier2 + Metal3 (tier=%lu metal3=%d)", (unsigned long)gDev.argumentBuffersSupport + 1,
              [gDev supportsFamily:MTLGPUFamilyMetal3]);
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.languageVersion = MTLLanguageVersion3_0;
    id<MTLLibrary> l = mklibo(MSL(
        struct A3 {
            device const float *in;
            device float *out;
            float scale;
            uint n;
            device float *outs[4];
            texture2d<float> tex;
        };
        kernel void ab3(device const A3 &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {
            if (i >= a.n)
                return;
            a.out[i] = a.in[i] * a.scale + a.tex.read(uint2(i % 8u, 0u)).x;
            a.outs[i & 3u][i >> 2] = float(i);
        }), co);
    id<MTLComputePipelineState> ps = mkcps(l, @"ab3");
    const NSUInteger n = 64;
    id<MTLBuffer> I = sbuf(n * 4), O = sbufv(n * 4, 0xee);
    float *in = I.contents, tv[8];
    for (NSUInteger i = 0; i < n; i++)
        in[i] = frand(-10, 10);
    for (int x = 0; x < 8; x++)
        tv[x] = (float)x * 10.0f;
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatR32Float, 8, 1, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(t, 0, 0, tv, 4);
    NSMutableArray *outs = [NSMutableArray array];
    struct {
        uint64_t in, out;
        float scale;
        uint32_t n;
        uint64_t outs[4];
        MTLResourceID tex;
    } a = { I.gpuAddress, O.gpuAddress, 1.5f, (uint32_t)n, { 0 }, t.gpuResourceID };
    _Static_assert(sizeof a == 64, "A3");
    for (int s = 0; s < 4; s++) {
        id<MTLBuffer> b = sbufv(16 * 4, 0xee);
        [outs addObject:b];
        a.outs[s] = b.gpuAddress;
    }
    id<MTLBuffer> AB = sbufd(&a, sizeof a);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setBuffer:AB offset:0 atIndex:0];
        [e useResource:I usage:MTLResourceUsageRead];
        [e useResource:O usage:MTLResourceUsageWrite];
        [e useResource:t usage:MTLResourceUsageRead];
        for (id<MTLBuffer> b in outs)
            [e useResource:b usage:MTLResourceUsageWrite];
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    });
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n; i++) {
        float e = in[i] * 1.5f + (float)(i % 8) * 10.0f, g2 = ((float *)[outs[i & 3] contents])[i >> 2];
        CHECK(fnear(o[i], e, 1e-6, 1e-5) && g2 == (float)i, "i=%lu expected %g/%g got %g/%g", (unsigned long)i, e, (float)i,
              o[i], g2);
    }
    return okf("raw gpuAddress pointers + gpuResourceID texture in MSL 3.0 struct ok");
}

// ------------------------------------------------------------------ texture compute
static int t_tex_read_write(void)
{
    if (gDev.readWriteTextureSupport == MTLReadWriteTextureTierNone)
        skipf("readWriteTextureSupport=None");
    id<MTLLibrary> l = mklib(MSL(
        kernel void rwf(texture2d<float, access::read_write> t [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
            float4 v = t.read(g);
            t.write(v * 2.0f + 1.0f, g);
        }
        kernel void rw8(texture2d<float, access::read_write> t [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
            float4 v = t.read(g);
            t.write(1.0f - v, g);
        }));
    const int W = 64, H = 64;
    float fv[W * H];
    for (int i = 0; i < W * H; i++)
        fv[i] = frand(-100, 100);
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatR32Float, W, H, NO, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                   MTLStorageModePrivate));
    upload(t, 0, 0, fv, 4);
    run2d(mkcps(l, @"rwf"), @[ t ], W, H);
    NSData *d = readtex(t, 0, 0, 4);
    const float *o = d.bytes;
    for (int i = 0; i < W * H; i++)
        CHECK(o[i] == fv[i] * 2.0f + 1.0f, "R32Float rw pixel %d expected %g got %g", i, fv[i] * 2.0f + 1.0f, o[i]);
    if (gDev.readWriteTextureSupport < MTLReadWriteTextureTier2)
        return okf("Tier1: R32Float read_write ok (RGBA8 rw needs Tier2)");
    uint8_t bv[W * H * 4];
    for (int i = 0; i < W * H * 4; i++)
        bv[i] = (uint8_t)rnd();
    id<MTLTexture> t8 = newtex(td2d(MTLPixelFormatRGBA8Unorm, W, H, NO,
                                    MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate));
    upload(t8, 0, 0, bv, 4);
    run2d(mkcps(l, @"rw8"), @[ t8 ], W, H);
    d = readtex(t8, 0, 0, 4);
    const uint8_t *ob = d.bytes;
    for (int i = 0; i < W * H * 4; i++)
        CHECK(ob[i] == 255 - bv[i], "RGBA8 rw byte %d expected %d got %d", i, 255 - bv[i], ob[i]);
    return okf("Tier2: R32Float and RGBA8Unorm read_write ok");
}

static int t_tex_write(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texture2d<float, access::write> t [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
            t.write(float4(float(g.x) / 63.0f, float(g.y) / 63.0f, float(g.x ^ g.y) / 63.0f, 1.0f), g);
        }));
    const int W = 64, H = 64;
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, W, H, NO, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead,
                                   MTLStorageModePrivate));
    run2d(mkcps(l, @"k"), @[ t ], W, H);
    NSData *d = readtex(t, 0, 0, 4);
    const uint8_t *p = d.bytes;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const uint8_t *q = p + (y * W + x) * 4;
            int e[4] = { (int)lrintf(x / 63.0f * 255), (int)lrintf(y / 63.0f * 255), (int)lrintf((x ^ y) / 63.0f * 255), 255 };
            for (int c = 0; c < 4; c++)
                CHECK(abs(q[c] - e[c]) <= 1, "pixel (%d,%d) ch %d expected %d got %d", x, y, c, e[c], q[c]);
        }
    return okf("access::write RGBA8Unorm 64x64 ok");
}

static void bilinear(const uint8_t *T, int W, int H, float u, float v, float out[4], int nearest)
{
    if (nearest) {
        int x = (int)floorf(u * W), y = (int)floorf(v * H);
        x = x < 0 ? 0 : x >= W ? W - 1 : x;
        y = y < 0 ? 0 : y >= H ? H - 1 : y;
        for (int c = 0; c < 4; c++)
            out[c] = T[(y * W + x) * 4 + c] / 255.0f;
        return;
    }
    float tx = u * W - 0.5f, ty = v * H - 0.5f;
    int x0 = (int)floorf(tx), y0 = (int)floorf(ty);
    float fx = tx - x0, fy = ty - y0;
    for (int c = 0; c < 4; c++) {
        float s = 0;
        for (int j = 0; j < 2; j++)
            for (int i = 0; i < 2; i++) {
                int xx = x0 + i, yy = y0 + j;
                xx = xx < 0 ? 0 : xx >= W ? W - 1 : xx;
                yy = yy < 0 ? 0 : yy >= H ? H - 1 : yy;
                s += T[(yy * W + xx) * 4 + c] / 255.0f * (i ? fx : 1 - fx) * (j ? fy : 1 - fy);
            }
        out[c] = s;
    }
}

static int t_tex_sample_compute(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texture2d<float> t [[texture(0)]], sampler sl [[sampler(0)]], device const float2 *uv [[buffer(0)]],
                      device float4 *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            constexpr sampler sn(filter::nearest, address::clamp_to_edge);
            o[i * 2] = t.sample(sn, uv[i], level(0.0f));
            o[i * 2 + 1] = t.sample(sl, uv[i], level(0.0f));
        }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    uint8_t T[4 * 4 * 4];
    for (int i = 0; i < 64; i++)
        T[i] = (uint8_t)rnd();
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, 4, 4, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(t, 0, 0, T, 4);
    id<MTLSamplerState> lin = mksampler(MTLSamplerMinMagFilterLinear, MTLSamplerMipFilterNotMipmapped,
                                        MTLSamplerAddressModeClampToEdge);
    const int n = 64;
    float uv[n * 2];
    for (int i = 0; i < n * 2; i++) {
        float f;
        do
            f = frand(0.02f, 0.98f);
        while (fabsf(f * 4 - rintf(f * 4)) < 0.03f);
        uv[i] = f;
    }
    id<MTLBuffer> U = sbufd(uv, sizeof uv), O = sbufv(n * 32, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:ps];
        [e setTexture:t atIndex:0];
        [e setSamplerState:lin atIndex:0];
        [e setBuffer:U offset:0 atIndex:0];
        [e setBuffer:O offset:0 atIndex:1];
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    });
    const float *o = O.contents;
    for (int i = 0; i < n; i++)
        for (int m = 0; m < 2; m++) {
            float e[4];
            bilinear(T, 4, 4, uv[i * 2], uv[i * 2 + 1], e, m == 0);
            for (int c = 0; c < 4; c++)
                CHECK(fnear(o[i * 8 + m * 4 + c], e[c], 0, m ? 0.01 : 1e-4), "%s sample %d uv=(%g,%g) ch %d expected %g got %g",
                      m ? "linear(arg sampler)" : "nearest(constexpr)", i, uv[i * 2], uv[i * 2 + 1], c, e[c],
                      o[i * 8 + m * 4 + c]);
        }
    return okf("compute sampling nearest(constexpr) + linear(arg) on RGBA8 ok");
}

static int t_tex_2d_array(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void w(texture2d_array<float, access::write> t [[texture(0)]], uint3 g [[thread_position_in_grid]]) {
            t.write(float4(float(g.z * 10000u + g.y * 100u + g.x)), g.xy, g.z);
        }
        kernel void r(texture2d_array<float, access::read> t [[texture(0)]], device float *o [[buffer(0)]],
                      uint3 g [[thread_position_in_grid]]) {
            o[(g.z * 16u + g.y) * 16u + g.x] = t.read(g.xy, g.z).x + 0.5f;
        }));
    MTLTextureDescriptor *d = td2d(MTLPixelFormatR32Float, 16, 16, NO, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                   MTLStorageModePrivate);
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = 4;
    id<MTLTexture> t = newtex(d);
    id<MTLComputePipelineState> pw = mkcps(l, @"w"), pr = mkcps(l, @"r");
    id<MTLBuffer> O = sbufv(16 * 16 * 4 * 4, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:pw];
        [e setTexture:t atIndex:0];
        [e dispatchThreads:MTLSizeMake(16, 16, 4) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    });
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:pr];
        [e setTexture:t atIndex:0];
        [e setBuffer:O offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(16, 16, 4) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    });
    const float *o = O.contents;
    for (int s = 0; s < 4; s++) {
        NSData *rd = readtex(t, s, 0, 4);
        const float *b = rd.bytes;
        for (int i = 0; i < 256; i++) {
            float e = (float)(s * 10000 + (i / 16) * 100 + i % 16);
            CHECK(b[i] == e, "blit readback slice %d texel %d expected %g got %g", s, i, e, b[i]);
            CHECK(o[s * 256 + i] == e + 0.5f, "shader read slice %d texel %d expected %g got %g", s, i, e + 0.5f, o[s * 256 + i]);
        }
    }
    return okf("texture2d_array 16x16x4 write/read/blit-slice ok");
}

static int t_tex_3d(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void w(texture3d<float, access::write> t [[texture(0)]], uint3 g [[thread_position_in_grid]]) {
            t.write(float4(float(g.z * 10000u + g.y * 100u + g.x)), g);
        }
        kernel void r(texture3d<float, access::read> t [[texture(0)]], device float *o [[buffer(0)]],
                      uint3 g [[thread_position_in_grid]]) {
            o[(g.z * 16u + g.y) * 16u + g.x] = t.read(g).x + 0.5f;
        }));
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = MTLTextureType3D;
    d.pixelFormat = MTLPixelFormatR32Float;
    d.width = 16;
    d.height = 16;
    d.depth = 8;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = newtex(d);
    id<MTLComputePipelineState> pw = mkcps(l, @"w"), pr = mkcps(l, @"r");
    id<MTLBuffer> O = sbufv(16 * 16 * 8 * 4, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:pw];
        [e setTexture:t atIndex:0];
        [e dispatchThreads:MTLSizeMake(16, 16, 8) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
    });
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:pr];
        [e setTexture:t atIndex:0];
        [e setBuffer:O offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(16, 16, 8) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
    });
    NSData *rd = readtex(t, 0, 0, 4);
    const float *b = rd.bytes, *o = O.contents;
    for (int i = 0; i < 16 * 16 * 8; i++) {
        float e = (float)((i / 256) * 10000 + ((i / 16) % 16) * 100 + i % 16);
        CHECK(b[i] == e, "blit readback texel %d expected %g got %g", i, e, b[i]);
        CHECK(o[i] == e + 0.5f, "shader read texel %d expected %g got %g", i, e + 0.5f, o[i]);
    }
    return okf("texture3d 16x16x8 write/read/blit ok");
}

static int t_tex_buffer(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texture_buffer<float, access::read> in [[texture(0)]], texture_buffer<float, access::write> out [[texture(1)]],
                      uint i [[thread_position_in_grid]]) {
            out.write(in.read(i) * 2.0f + float4(float(i)), i);
        }));
    const NSUInteger n = 1024;
    NSUInteger align = [gDev minimumTextureBufferAlignmentForPixelFormat:MTLPixelFormatRGBA32Float];
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                     width:n
                                                                           resourceOptions:MTLResourceStorageModeShared
                                                                                     usage:MTLTextureUsageShaderRead |
                                                                                           MTLTextureUsageShaderWrite];
    id<MTLBuffer> I = sbuf(n * 16), O = sbufv(n * 16, 0xee);
    float *in = I.contents;
    for (NSUInteger i = 0; i < n * 4; i++)
        in[i] = frand(-100, 100);
    id<MTLTexture> ti = [I newTextureWithDescriptor:d offset:0 bytesPerRow:n * 16];
    id<MTLTexture> to = [O newTextureWithDescriptor:d offset:0 bytesPerRow:n * 16];
    CHECK(ti && to, "buffer newTextureWithDescriptor (TextureBuffer, align %lu) returned nil", (unsigned long)align);
    run1d(mkcps(l, @"k"), @[ ti, to ], n, 64);
    const float *o = O.contents;
    for (NSUInteger i = 0; i < n * 4; i++)
        CHECK(o[i] == in[i] * 2.0f + (float)(i / 4), "element %lu expected %g got %g", (unsigned long)i,
              in[i] * 2.0f + (float)(i / 4), o[i]);
    return okf("texture_buffer read/write over shared MTLBuffer ok (align %lu)", (unsigned long)align);
}

static int t_tex_int_formats(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texture2d<uint, access::write> tu [[texture(0)]], texture2d<int, access::write> ti [[texture(1)]],
                      uint2 g [[thread_position_in_grid]]) {
            tu.write(uint4(g.x, g.y, g.x * g.y, 65535u - g.x), g);
            ti.write(int4(int(g.x) - int(g.y) * 1000), g);
        }));
    const int W = 32, H = 32;
    id<MTLTexture> tu = newtex(td2d(MTLPixelFormatRGBA16Uint, W, H, NO, MTLTextureUsageShaderWrite, MTLStorageModePrivate));
    id<MTLTexture> ti = newtex(td2d(MTLPixelFormatR32Sint, W, H, NO, MTLTextureUsageShaderWrite, MTLStorageModePrivate));
    run2d(mkcps(l, @"k"), @[ tu, ti ], W, H);
    NSData *du = readtex(tu, 0, 0, 8), *di = readtex(ti, 0, 0, 4);
    const uint16_t *u = du.bytes;
    const int32_t *s = di.bytes;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const uint16_t *q = u + (y * W + x) * 4;
            CHECK(q[0] == x && q[1] == y && q[2] == x * y && q[3] == 65535 - x, "RGBA16Uint (%d,%d) got %u,%u,%u,%u", x, y,
                  q[0], q[1], q[2], q[3]);
            CHECK(s[y * W + x] == x - y * 1000, "R32Sint (%d,%d) expected %d got %d", x, y, x - y * 1000, s[y * W + x]);
        }
    return okf("RGBA16Uint + R32Sint shader writes ok");
}

static int t_tex_linear_buffer(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void w(texture2d<float, access::write> t [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
            t.write(float4(float(g.x) / 255.0f, float(g.y) / 255.0f, 1.0f, 0.0f), g);
        }
        kernel void r(texture2d<float, access::read> t [[texture(0)]], device uint *o [[buffer(0)]],
                      uint2 g [[thread_position_in_grid]]) {
            o[g.y * 64u + g.x] = pack_float_to_unorm4x8(t.read(g));
        }));
    const int W = 64, H = 64;
    NSUInteger al = [gDev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger bpr = (W * 4 + al - 1) / al * al;
    id<MTLBuffer> B = sbufv(bpr * H, 0xee), O = sbufv(W * H * 4, 0xee);
    id<MTLTexture> t = [B newTextureWithDescriptor:td2d(MTLPixelFormatRGBA8Unorm, W, H, NO,
                                                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                                        MTLStorageModeShared)
                                            offset:0
                                       bytesPerRow:bpr];
    CHECK(t, "buffer-backed linear texture (bpr %lu) returned nil", (unsigned long)bpr);
    run2d(mkcps(l, @"w"), @[ t ], W, H);
    const uint8_t *b = B.contents;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const uint8_t *q = b + y * bpr + x * 4;
            CHECK(q[0] == x && q[1] == y && q[2] == 255 && q[3] == 0, "GPU->buffer (%d,%d) got %u,%u,%u,%u", x, y, q[0], q[1],
                  q[2], q[3]);
        }
    uint8_t *bw = B.contents;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W * 4; x++)
            bw[y * bpr + x] = (uint8_t)(x * 3 + y);
    run2d(mkcps(l, @"r"), @[ t, O ], W, H);
    const uint8_t *o = O.contents;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W * 4; x++)
            CHECK(o[y * W * 4 + x] == (uint8_t)(x * 3 + y), "CPU->texture read byte (%d,%d) expected %u got %u", x, y,
                  (uint8_t)(x * 3 + y), o[y * W * 4 + x]);
    return okf("buffer-backed linear RGBA8 texture (bpr %lu) GPU write->CPU and CPU write->GPU read ok", (unsigned long)bpr);
}

static int t_tex_queries_gather(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void q(texture2d<float> t [[texture(0)]], texture2d_array<float> ta [[texture(1)]], texture3d<float> t3 [[texture(2)]],
                      device uint *o [[buffer(0)]], device float4 *g [[buffer(1)]]) {
            o[0] = t.get_width();
            o[1] = t.get_height();
            o[2] = t.get_num_mip_levels();
            o[3] = t.get_width(1);
            o[4] = ta.get_array_size();
            o[5] = t3.get_depth();
            o[6] = uint(t.read(uint2(1, 1), 1).x * 255.0f + 0.5f);
            constexpr sampler s(filter::nearest);
            g[0] = t.gather(s, float2(5.0f / 16.0f, 7.0f / 16.0f));
        }));
    MTLTextureDescriptor *d = td2d(MTLPixelFormatRGBA8Unorm, 16, 16, YES, MTLTextureUsageShaderRead, MTLStorageModePrivate);
    id<MTLTexture> t = newtex(d);
    uint8_t l0[16 * 16 * 4], l1[8 * 8 * 4];
    for (int i = 0; i < 256; i++)
        for (int c = 0; c < 4; c++)
            l0[i * 4 + c] = (uint8_t)(c == 0 ? i : 255);
    memset(l1, 77, sizeof l1);
    upload(t, 0, 0, l0, 4);
    upload(t, 0, 1, l1, 4);
    MTLTextureDescriptor *da = td2d(MTLPixelFormatRGBA8Unorm, 4, 4, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate);
    da.textureType = MTLTextureType2DArray;
    da.arrayLength = 3;
    MTLTextureDescriptor *d3 = td2d(MTLPixelFormatRGBA8Unorm, 4, 4, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate);
    d3.textureType = MTLTextureType3D;
    d3.depth = 5;
    id<MTLTexture> ta = newtex(da), t3 = newtex(d3);
    id<MTLBuffer> O = sbufv(32, 0xee), G = sbufv(16, 0xee);
    compute(^(id<MTLComputeCommandEncoder> e) {
        [e setComputePipelineState:mkcps(l, @"q")];
        [e setTexture:t atIndex:0];
        [e setTexture:ta atIndex:1];
        [e setTexture:t3 atIndex:2];
        [e setBuffer:O offset:0 atIndex:0];
        [e setBuffer:G offset:0 atIndex:1];
        [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    });
    const uint32_t *o = O.contents;
    uint32_t e[7] = { 16, 16, 5, 8, 3, 5, 77 };
    static const char *nm[] = { "get_width", "get_height", "get_num_mip_levels", "get_width(1)", "get_array_size", "get_depth",
                                "read(lod 1)" };
    for (int i = 0; i < 7; i++)
        CHECK(o[i] == e[i], "%s expected %u got %u", nm[i], e[i], o[i]);
    const float *g = G.contents;
    float eg[4] = { (4 + 7 * 16) / 255.0f, (5 + 7 * 16) / 255.0f, (5 + 6 * 16) / 255.0f, (4 + 6 * 16) / 255.0f };
    for (int c = 0; c < 4; c++)
        CHECK(fnear(g[c], eg[c], 0, 1e-4), "gather comp %d expected %g got %g", c, eg[c], g[c]);
    return okf("texture size/mip/array/depth queries, read(lod), gather ok");
}

static int t_tex_cube_sample(void)
{
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texturecube<float> t [[texture(0)]], device float4 *o [[buffer(0)]]) {
            constexpr sampler s(filter::nearest);
            o[0] = t.sample(s, float3(1, 0, 0), level(0.0f));
            o[1] = t.sample(s, float3(-1, 0, 0), level(0.0f));
            o[2] = t.sample(s, float3(0, 1, 0), level(0.0f));
            o[3] = t.sample(s, float3(0, -1, 0), level(0.0f));
            o[4] = t.sample(s, float3(0, 0, 1), level(0.0f));
            o[5] = t.sample(s, float3(0, 0, -1), level(0.0f));
        }));
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:8
                                                                               mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = newtex(d);
    for (int f = 0; f < 6; f++) {
        uint8_t px[8 * 8 * 4];
        for (int i = 0; i < 64; i++) {
            px[i * 4] = (uint8_t)(f * 40);
            px[i * 4 + 1] = (uint8_t)(255 - f * 40);
            px[i * 4 + 2] = 7;
            px[i * 4 + 3] = 255;
        }
        upload(t, f, 0, px, 4);
    }
    id<MTLBuffer> O = sbufv(6 * 16, 0xee);
    run1d(mkcps(l, @"k"), @[ O, t ], 1, 1);
    const float *o = O.contents;
    for (int f = 0; f < 6; f++)
        CHECK(fnear(o[f * 4], f * 40 / 255.0, 0, 1e-3) && fnear(o[f * 4 + 1], (255 - f * 40) / 255.0, 0, 1e-3),
              "cube face %d sampled %g,%g,%g,%g", f, o[f * 4], o[f * 4 + 1], o[f * 4 + 2], o[f * 4 + 3]);
    return okf("texturecube 6-face sampling ok");
}

// ------------------------------------------------------------------ buffers / memory
static int t_buffer_256mb(void)
{
    const NSUInteger len = 256ul << 20, words = len / 4, stride = 262144;
    id<MTLBuffer> B = newbuf(len, MTLResourceStorageModeShared);
    uint32_t *b = B.contents;
    for (NSUInteger k = 0; k < 256; k++)
        b[k * stride + 1] = (uint32_t)(k * 3);
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint *b [[buffer(0)]], constant uint &total [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            b[i * 262144u] = i ^ 0xA5A5A5A5u;
            b[i * 262144u + 2u] = b[i * 262144u + 1u] + 1u;
            if (i == 0u)
                b[total - 1u] = 0x12345678u;
        }));
    run1d(mkcps(l, @"k"), @[ B, U32((uint32_t)words) ], 256, 64);
    for (NSUInteger k = 0; k < 256; k++)
        CHECK(b[k * stride] == (k ^ 0xA5A5A5A5u) && b[k * stride + 2] == k * 3 + 1, "MB %lu: got %#x / %u", (unsigned long)k,
              b[k * stride], b[k * stride + 2]);
    CHECK(b[words - 1] == 0x12345678u, "last element got %#x", b[words - 1]);
    return okf("256 MB shared buffer: GPU touched every MB + last word, CPU<->GPU ok");
}

static int t_buffer_private_blit(void)
{
    const NSUInteger len = 64ul << 20, words = len / 4;
    id<MTLBuffer> P = newbuf(len, MTLResourceStorageModePrivate), S = sbufv(len, 0xee);
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] = i * 2654435761u; }));
    id<MTLComputePipelineState> ps = mkcps(l, @"k");
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:ps];
    [e setBuffer:P offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(words, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    [e endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:P sourceOffset:0 toBuffer:S destinationOffset:0 size:len];
    [be endEncoding];
    waitcb(cb, "fill+blit");
    const uint32_t *s = S.contents;
    for (NSUInteger i = 0; i < words; i += 4093)
        CHECK(s[i] == (uint32_t)(i * 2654435761u), "word %lu expected %#x got %#x", (unsigned long)i,
              (uint32_t)(i * 2654435761u), s[i]);
    CHECK(s[words - 1] == (uint32_t)((words - 1) * 2654435761u), "last word got %#x", s[words - 1]);
    return okf("64 MB private buffer filled by kernel, blitted to shared ok");
}

static int t_buffer_managed(void)
{
    const NSUInteger n = 16384;
    id<MTLBuffer> M = newbuf(n * 4, MTLResourceStorageModeManaged);
    uint32_t *m = M.contents;
    for (NSUInteger i = 0; i < n; i++)
        m[i] = (uint32_t)i;
    [M didModifyRange:NSMakeRange(0, n * 4)];
    id<MTLComputePipelineState> ps = mkcps(
        mklib(MSL(kernel void k(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] = b[i] * 2u + 1u; })),
        @"k");
    for (int round = 0; round < 2; round++) {
        id<MTLCommandBuffer> cb = [gQ commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        [e setBuffer:M offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [e endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be synchronizeResource:M];
        [be endEncoding];
        waitcb(cb, "managed round");
        for (NSUInteger i = 0; i < n; i++) {
            uint32_t e0 = (uint32_t)i * 2 + 1, ex = round == 0 ? e0 : (i >= 1000 && i < 2000 ? 7u : e0) * 2 + 1;
            CHECK(m[i] == ex, "round %d element %lu expected %u got %u", round, (unsigned long)i, ex, m[i]);
        }
        if (round == 0) {
            for (NSUInteger i = 1000; i < 2000; i++)
                m[i] = 7;
            [M didModifyRange:NSMakeRange(1000 * 4, 1000 * 4)];
        }
    }
    return okf("managed buffer didModifyRange + synchronizeResource round trips ok");
}

// ------------------------------------------------------------------ queues / sync
static id<MTLComputePipelineState> incPS(void)
{
    static id<MTLComputePipelineState> ps;
    if (!ps)
        ps = mkcps(mklib(MSL(kernel void inc(device uint *a [[buffer(0)]], constant uint &k [[buffer(1)]]) {
                         a[0] += 1u;
                         a[1u + k] = k + 1u;
                     })),
                   @"inc");
    return ps;
}
static id<MTLCommandBuffer> incCB(id<MTLCommandQueue> q, id<MTLBuffer> b, uint32_t k)
{
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:incPS()];
    [e setBuffer:b offset:0 atIndex:0];
    [e setBytes:&k length:4 atIndex:1];
    [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [e endEncoding];
    return cb;
}

static int t_many_cbs(void)
{
    const uint32_t N = 500;
    id<MTLCommandQueue> q = [gDev newCommandQueueWithMaxCommandBufferCount:1024];
    id<MTLBuffer> B = sbuf((N + 1) * 4);
    NSMutableArray *cbs = [NSMutableArray array];
    double t0 = now();
    for (uint32_t k = 0; k < N; k++) {
        id<MTLCommandBuffer> cb = incCB(q, B, k);
        [cb commit];
        [cbs addObject:cb];
    }
    waitcb(cbs.lastObject, "last of 500");
    double ms = (now() - t0) * 1000;
    for (uint32_t k = 0; k < N; k++)
        waitcb(cbs[k], "earlier cb");
    const uint32_t *b = B.contents;
    CHECK(b[0] == N, "serial counter expected %u got %u", N, b[0]);
    for (uint32_t k = 0; k < N; k++)
        CHECK(b[1 + k] == k + 1, "cb %u marker got %u", k, b[1 + k]);
    return okf("500 command buffers in %.1f ms (%.3f ms each), in-order", ms, ms / N);
}

static int t_multi_queue(void)
{
    const int Q = 4, N = 25;
    NSMutableArray *qs = [NSMutableArray array], *bufs = [NSMutableArray array], *cbs = [NSMutableArray array];
    for (int i = 0; i < Q; i++) {
        [qs addObject:[gDev newCommandQueue]];
        [bufs addObject:sbuf((N + 1) * 4)];
    }
    for (int k = 0; k < N; k++)
        for (int i = 0; i < Q; i++) {
            id<MTLCommandBuffer> cb = incCB(qs[i], bufs[i], (uint32_t)k);
            [cb commit];
            [cbs addObject:cb];
        }
    for (id<MTLCommandBuffer> cb in cbs)
        waitcb(cb, "multi-queue cb");
    for (int i = 0; i < Q; i++) {
        const uint32_t *b = [bufs[i] contents];
        CHECK(b[0] == N, "queue %d counter expected %d got %u", i, N, b[0]);
    }
    return okf("%d queues x %d command buffers ok", Q, N);
}

static _Atomic int gSched, gDone, gBadStatus, gOrderBad, gLastDone;
static int t_completion_handlers(void)
{
    const int N = 50;
    gSched = gDone = gBadStatus = gOrderBad = 0;
    gLastDone = -1;
    id<MTLBuffer> B = sbuf((N + 1) * 4);
    for (int k = 0; k < N; k++) {
        id<MTLCommandBuffer> cb = incCB(gQ, B, (uint32_t)k);
        [cb addScheduledHandler:^(id<MTLCommandBuffer> c) {
            atomic_fetch_add(&gSched, 1);
        }];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
            if (c.status != MTLCommandBufferStatusCompleted)
                atomic_fetch_add(&gBadStatus, 1);
            int prev = atomic_exchange(&gLastDone, k);
            if (prev > k)
                atomic_fetch_add(&gOrderBad, 1);
            atomic_fetch_add(&gDone, 1);
        }];
        [cb commit];
    }
    double t0 = now();
    while ((gDone < N || gSched < N) && now() - t0 < gTimeout)
        usleep(1000);
    if (gDone < N || gSched < N)
        timeoutf("after %.0f s: %d/%d scheduled handlers, %d/%d completed handlers fired", gTimeout, (int)gSched, N,
                 (int)gDone, N);
    CHECK(!gBadStatus, "%d completed handlers saw status != Completed", (int)gBadStatus);
    CHECK(((uint32_t *)B.contents)[0] == N, "counter %u", ((uint32_t *)B.contents)[0]);
    return okf("50 scheduled + 50 completed handlers fired (%d out-of-order completions)", (int)gOrderBad);
}

static id<MTLComputePipelineState> pairPS(NSString *name)
{
    static id<MTLLibrary> l;
    if (!l)
        l = mklib(MSL(
            kernel void wr(device uint *x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] = i * 7u + 1u; }
            kernel void rd(device const uint *x [[buffer(0)]], device uint *y [[buffer(1)]], constant uint &n [[buffer(2)]],
                           uint i [[thread_position_in_grid]]) { y[i] = x[n - 1u - i] * 2u; }));
    return mkcps(l, name);
}
static void encWr(id<MTLCommandBuffer> cb, id<MTLBuffer> X, uint32_t n)
{
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pairPS(@"wr")];
    [e setBuffer:X offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e endEncoding];
}
static void encRd(id<MTLCommandBuffer> cb, id<MTLBuffer> X, id<MTLBuffer> Y, uint32_t n)
{
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pairPS(@"rd")];
    [e setBuffer:X offset:0 atIndex:0];
    [e setBuffer:Y offset:0 atIndex:1];
    [e setBytes:&n length:4 atIndex:2];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e endEncoding];
}
static void checkPair(id<MTLBuffer> Y, uint32_t n, const char *what)
{
    const uint32_t *y = Y.contents;
    for (uint32_t i = 0; i < n; i++)
        CHECK(y[i] == ((n - 1 - i) * 7 + 1) * 2, "%s: y[%u] expected %u got %u", what, i, ((n - 1 - i) * 7 + 1) * 2, y[i]);
}

static int event_cross_queue(BOOL shared)
{
    const uint32_t n = 65536;
    id<MTLCommandQueue> qa = [gDev newCommandQueue], qb = [gDev newCommandQueue];
    id<MTLEvent> ev = shared ? [gDev newSharedEvent] : [gDev newEvent];
    CHECK(ev, "newEvent returned nil");
    id<MTLBuffer> X = sbuf(n * 4), Y = sbufv(n * 4, 0xee);
    id<MTLCommandBuffer> cw = [qb commandBuffer];
    [cw encodeWaitForEvent:ev value:1];
    encRd(cw, X, Y, n);
    [cw encodeSignalEvent:ev value:2];
    [cw commit];
    usleep(20000);
    id<MTLCommandBuffer> cs = [qa commandBuffer];
    encWr(cs, X, n);
    [cs encodeSignalEvent:ev value:1];
    [cs commit];
    waitcb(cs, "signaling cb");
    waitcb(cw, "waiting cb");
    checkPair(Y, n, "reader after event wait");
    if (shared)
        CHECK(((id<MTLSharedEvent>)ev).signaledValue == 2, "signaledValue expected 2 got %llu",
              ((id<MTLSharedEvent>)ev).signaledValue);
    return okf("%s: queue B waited for queue A's signal, data visible", shared ? "MTLSharedEvent" : "MTLEvent");
}
static int t_shared_event_gpu(void) { return event_cross_queue(YES); }
static int t_event_gpu(void) { return event_cross_queue(NO); }

static int t_shared_event_cpu_signal(void)
{
    const uint32_t n = 4096;
    id<MTLSharedEvent> ev = [gDev newSharedEvent];
    id<MTLBuffer> X = sbufv(n * 4, 0xee);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    [cb encodeWaitForEvent:ev value:5];
    encWr(cb, X, n);
    [cb commit];
    usleep(150000);
    MTLCommandBufferStatus st = cb.status;
    uint32_t x0 = ((uint32_t *)X.contents)[10];
    CHECK(st != MTLCommandBufferStatusCompleted && x0 == 0xeeeeeeeeu,
          "GPU did not wait for unsignaled event (status %ld, x[10]=%#x)", (long)st, x0);
    ev.signaledValue = 5;
    waitcb(cb, "cb waiting on CPU signal");
    CHECK(((uint32_t *)X.contents)[10] == 71, "x[10] after signal got %u", ((uint32_t *)X.contents)[10]);
    return okf("GPU blocked until CPU set signaledValue=5 (status while blocked %ld)", (long)st);
}

static _Atomic int gNotified;
static int t_shared_event_listener(void)
{
    id<MTLSharedEvent> ev = [gDev newSharedEvent];
    MTLSharedEventListener *lis = [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_queue_create("mtlsuite.ev", 0)];
    gNotified = 0;
    [ev notifyListener:lis
               atValue:2
                 block:^(id<MTLSharedEvent> e, uint64_t v) {
                     gNotified = (int)v;
                 }];
    id<MTLBuffer> X = sbuf(4096 * 4);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    encWr(cb, X, 4096);
    [cb encodeSignalEvent:ev value:2];
    [cb commit];
    BOOL ok = [ev waitUntilSignaledValue:2 timeoutMS:(uint64_t)(gTimeout * 1000)];
    if (!ok)
        timeoutf("waitUntilSignaledValue:2 timed out (signaledValue %llu, cb status %ld)", ev.signaledValue, (long)cb.status);
    waitcb(cb, "signal cb");
    double t0 = now();
    while (!gNotified && now() - t0 < 5)
        usleep(1000);
    CHECK(gNotified == 2, "notifyListener block did not fire within 5 s (got %d)", (int)gNotified);
    return okf("waitUntilSignaledValue + notifyListener fired");
}

static int t_fence_untracked(void)
{
    const uint32_t n = 65536;
    MTLResourceOptions o = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
    id<MTLBuffer> X = newbuf(n * 4, o), Y = newbuf(n * 4, o), Z = newbuf(n * 4, o), W = newbuf(n * 4, o);
    memset(Y.contents, 0xee, n * 4);
    id<MTLFence> f1 = [gDev newFence], f2 = [gDev newFence];
    CHECK(f1 && f2, "newFence returned nil");
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:pairPS(@"wr")];
    [e setBuffer:X offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e updateFence:f1];
    [e endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be fillBuffer:Z range:NSMakeRange(0, n * 4) value:0x01];
    [be updateFence:f2];
    [be endEncoding];
    e = [cb computeCommandEncoder];
    [e waitForFence:f1];
    [e waitForFence:f2];
    [e setComputePipelineState:pairPS(@"rd")];
    [e setBuffer:X offset:0 atIndex:0];
    [e setBuffer:Y offset:0 atIndex:1];
    [e setBytes:&n length:4 atIndex:2];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e setBuffer:Z offset:0 atIndex:0];
    [e setBuffer:W offset:0 atIndex:1];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e endEncoding];
    waitcb(cb, "fence cb");
    checkPair(Y, n, "compute->compute fence");
    const uint32_t *w = W.contents;
    for (uint32_t i = 0; i < n; i++)
        CHECK(w[i] == 0x01010101u * 2, "blit->compute fence: w[%u] got %#x", i, w[i]);
    return okf("untracked buffers: compute->compute and blit->compute MTLFence ok");
}

static int t_concurrent_dispatch(void)
{
    const uint32_t n = 65536;
    id<MTLLibrary> l = mklib(MSL(
        kernel void a(device uint *x [[buffer(0)]], uint i [[thread_position_in_grid]]) { x[i] = i * 3u; }
        kernel void b(device const uint *x [[buffer(0)]], device uint *y [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            y[i] = x[65535u - i] + 1u;
        }
        kernel void c(device const uint *y [[buffer(0)]], device uint *z [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            z[i] = y[(i * 7u) & 65535u] * 2u;
        }));
    id<MTLComputePipelineState> pa = mkcps(l, @"a"), pb = mkcps(l, @"b"), pc = mkcps(l, @"c");
    id<MTLBuffer> X = sbuf(n * 4), Y = sbuf(n * 4), Z = sbuf(n * 4), P = sbuf(n * 4), Q = sbuf(n * 4);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
    CHECK(e, "computeCommandEncoderWithDispatchType:Concurrent returned nil");
    MTLSize g = MTLSizeMake(n, 1, 1), t = MTLSizeMake(256, 1, 1);
    [e setComputePipelineState:pa];
    [e setBuffer:X offset:0 atIndex:0];
    [e dispatchThreads:g threadsPerThreadgroup:t];
    [e setBuffer:P offset:0 atIndex:0];  // independent, no barrier needed
    [e dispatchThreads:g threadsPerThreadgroup:t];
    [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
    [e setComputePipelineState:pb];
    [e setBuffer:X offset:0 atIndex:0];
    [e setBuffer:Y offset:0 atIndex:1];
    [e dispatchThreads:g threadsPerThreadgroup:t];
    [e setBuffer:P offset:0 atIndex:0];
    [e setBuffer:Q offset:0 atIndex:1];
    [e dispatchThreads:g threadsPerThreadgroup:t];
    id<MTLResource> rs[1] = { Y };
    [e memoryBarrierWithResources:rs count:1];
    [e setComputePipelineState:pc];
    [e setBuffer:Y offset:0 atIndex:0];
    [e setBuffer:Z offset:0 atIndex:1];
    [e dispatchThreads:g threadsPerThreadgroup:t];
    [e endEncoding];
    waitcb(cb, "concurrent encoder");
    const uint32_t *y = Y.contents, *z = Z.contents, *q = Q.contents;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t ey = (65535 - i) * 3 + 1;
        CHECK(y[i] == ey && q[i] == ey, "after scope barrier: y[%u]=%u q[%u]=%u expected %u", i, y[i], i, q[i], ey);
        uint32_t ez = ((65535 - ((i * 7) & 65535)) * 3 + 1) * 2;
        CHECK(z[i] == ez, "after resource barrier: z[%u] expected %u got %u", i, ez, z[i]);
    }
    return okf("MTLDispatchTypeConcurrent + memoryBarrierWithScope/Resources ok");
}

// ------------------------------------------------------------------ blit
static int t_blit_buffer_copy_fill(void)
{
    const NSUInteger n = 65536;
    id<MTLBuffer> S = sbuf(n), Dd = sbufv(n, 0x11);
    uint8_t *s = S.contents;
    for (NSUInteger i = 0; i < n; i++)
        s[i] = (uint8_t)rnd();
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:S sourceOffset:1000 toBuffer:Dd destinationOffset:4000 size:20000];
    [be fillBuffer:Dd range:NSMakeRange(30000, 10000) value:0xab];
    [be endEncoding];
    waitcb(cb, "blit");
    const uint8_t *d = Dd.contents;
    for (NSUInteger i = 0; i < n; i++) {
        uint8_t e = 0x11;
        if (i >= 4000 && i < 24000)
            e = s[i - 3000];
        if (i >= 30000 && i < 40000)
            e = 0xab;
        CHECK(d[i] == e, "byte %lu expected %#x got %#x", (unsigned long)i, e, d[i]);
    }
    return okf("copyFromBuffer (offsets) + fillBuffer ok");
}

static int t_blit_buffer_texture(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, W, H, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    uint8_t zero[W * H * 4], sub[32 * 16 * 4];
    memset(zero, 0x22, sizeof zero);
    for (int i = 0; i < (int)sizeof sub; i++)
        sub[i] = (uint8_t)rnd();
    upload(t, 0, 0, zero, 4);
    uploado(t, 0, 0, MTLOriginMake(8, 4, 0), MTLSizeMake(32, 16, 1), sub, 32 * 4, 32 * 16 * 4, MTLBlitOptionNone);
    NSData *d = readtex(t, 0, 0, 4);
    const uint8_t *p = d.bytes;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            for (int c = 0; c < 4; c++) {
                int in = x >= 8 && x < 40 && y >= 4 && y < 20;
                uint8_t e = in ? sub[((y - 4) * 32 + (x - 8)) * 4 + c] : 0x22;
                CHECK(p[(y * W + x) * 4 + c] == e, "pixel (%d,%d) ch %d expected %#x got %#x", x, y, c, e,
                      p[(y * W + x) * 4 + c]);
            }
    // sub-region texture -> buffer with an origin
    id<MTLBuffer> B = sbufv(16 * 8 * 4, 0xee);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(10, 6, 0) sourceSize:MTLSizeMake(16, 8, 1)
                 toBuffer:B destinationOffset:0 destinationBytesPerRow:16 * 4 destinationBytesPerImage:16 * 8 * 4];
    [be endEncoding];
    waitcb(cb, "tex->buf sub-region");
    const uint8_t *b = B.contents;
    for (int y = 0; y < 8; y++)
        for (int x = 0; x < 16; x++)
            CHECK(!memcmp(b + (y * 16 + x) * 4, p + ((y + 6) * W + x + 10) * 4, 4), "sub-region readback (%d,%d) mismatch", x, y);
    return okf("copyFromBuffer:toTexture (origin 8,4) + copyFromTexture:toBuffer (origin 10,6) ok");
}

static void mipPattern(uint8_t *p, int w, int h, int slice, int level)
{
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            uint8_t *q = p + (y * w + x) * 4;
            q[0] = (uint8_t)(x * 7 + y);
            q[1] = (uint8_t)(slice * 50 + level * 9);
            q[2] = (uint8_t)(y * 5 + x * 3);
            q[3] = 255;
        }
}
static int t_blit_texture_texture(void)
{
    MTLTextureDescriptor *d = td2d(MTLPixelFormatRGBA8Unorm, 32, 32, YES, MTLTextureUsageShaderRead, MTLStorageModePrivate);
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = 3;
    id<MTLTexture> src = newtex(d), full = newtex(d);
    d.arrayLength = 2;
    id<MTLTexture> dst = newtex(d);
    uint8_t buf[32 * 32 * 4];
    for (int s = 0; s < 3; s++)
        for (int lv = 0; lv < (int)src.mipmapLevelCount; lv++) {
            int w = 32 >> lv;
            mipPattern(buf, w, w, s, lv);
            upload(src, s, lv, buf, 4);
            if (s < 2) {
                memset(buf, 0x33, sizeof buf);
                upload(dst, s, lv, buf, 4);
            }
        }
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:src sourceSlice:2 sourceLevel:1 sourceOrigin:MTLOriginMake(2, 3, 0) sourceSize:MTLSizeMake(8, 5, 1)
              toTexture:dst destinationSlice:1 destinationLevel:0 destinationOrigin:MTLOriginMake(5, 6, 0)];
    [be copyFromTexture:src sourceSlice:0 sourceLevel:2 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(8, 8, 1)
              toTexture:dst destinationSlice:0 destinationLevel:2 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [be copyFromTexture:src toTexture:full];
    [be endEncoding];
    waitcb(cb, "tex->tex blits");
    uint8_t ref[32 * 32 * 4];
    NSData *r = readtex(dst, 1, 0, 4);
    const uint8_t *p = r.bytes;
    mipPattern(ref, 16, 16, 2, 1);
    for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) {
            int in = x >= 5 && x < 13 && y >= 6 && y < 11;
            const uint8_t *q = p + (y * 32 + x) * 4;
            if (in)
                CHECK(!memcmp(q, ref + ((y - 6 + 3) * 16 + (x - 5 + 2)) * 4, 4),
                      "slice2/lvl1 -> slice1/lvl0 region: dst (%d,%d) got %u,%u,%u,%u", x, y, q[0], q[1], q[2], q[3]);
            else
                CHECK(q[0] == 0x33 && q[1] == 0x33, "dst slice1 outside region (%d,%d) clobbered: %u,%u", x, y, q[0], q[1]);
        }
    r = readtex(dst, 0, 2, 4);
    mipPattern(ref, 8, 8, 0, 2);
    CHECK(!memcmp(r.bytes, ref, 8 * 8 * 4), "slice0/lvl2 whole-level copy mismatch");
    NSMutableString *bad = [NSMutableString string];
    for (int s = 0; s < 3; s++)
        for (int lv = 0; lv < 6; lv++) {
            r = readtex(full, s, lv, 4);
            int w = 32 >> lv;
            mipPattern(ref, w, w, s, lv);
            if (memcmp(r.bytes, ref, w * w * 4)) {
                const uint8_t *g = r.bytes;
                [bad appendFormat:@"slice %d level %d (%dx%d) texel0 want %u,%u,%u,%u got %u,%u,%u,%u; ", s, lv, w, w, ref[0],
                                  ref[1], ref[2], ref[3], g[0], g[1], g[2], g[3]];
            }
        }
    CHECK(!bad.length, "copyFromTexture:toTexture: (whole 32x32x3, 6 mips) mismatches: %s", bad.UTF8String);
    return okf("texture->texture copies with slices/levels/origins + whole-texture copy ok");
}

static int t_blit_generate_mipmaps(void)
{
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, 64, 64, YES,
                                   MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, MTLStorageModePrivate));
    uint8_t buf[64 * 64 * 4];
    for (int y = 0; y < 64; y++)
        for (int x = 0; x < 64; x++) {
            uint8_t *q = buf + (y * 64 + x) * 4;
            q[0] = (uint8_t)(x * 4);
            q[1] = ((x + y) & 1) ? 200 : 0;
            q[2] = 50;
            q[3] = 255;
        }
    upload(t, 0, 0, buf, 4);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be generateMipmapsForTexture:t];
    [be endEncoding];
    waitcb(cb, "generateMipmaps");
    for (int lv = 1; lv < (int)t.mipmapLevelCount; lv++) {
        int w = 64 >> lv, bs = 1 << lv;
        NSData *r = readtex(t, 0, lv, 4);
        const uint8_t *p = r.bytes;
        for (int y = 0; y < w; y++)
            for (int x = 0; x < w; x++) {
                const uint8_t *q = p + (y * w + x) * 4;
                double er = 4.0 * (x * bs + (bs - 1) / 2.0);
                CHECK(fabs(q[0] - er) <= 3 && abs(q[1] - 100) <= 3 && abs(q[2] - 50) <= 1 && q[3] == 255,
                      "level %d pixel (%d,%d) expected ~%.1f,100,50,255 got %u,%u,%u,%u", lv, x, y, er, q[0], q[1], q[2], q[3]);
            }
    }
    return okf("generateMipmapsForTexture 64x64 -> 7 levels box-filtered ok");
}

static int t_tex_cpu_managed(void)
{
    const int W = 64, H = 64;
    id<MTLLibrary> l = mklib(MSL(
        kernel void inv(texture2d<float> s [[texture(0)]], texture2d<float, access::write> d [[texture(1)]],
                        uint2 g [[thread_position_in_grid]]) {
            float4 c = s.read(g);
            d.write(float4(1.0f - c.rgb, c.a), g);
        }
        kernel void rd(texture2d<float> s [[texture(0)]], device uint *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
            o[g.y * 64u + g.x] = pack_float_to_unorm4x8(s.read(g));
        }));
    MTLTextureUsage u = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> src = newtex(td2d(MTLPixelFormatRGBA8Unorm, W, H, NO, u, MTLStorageModeManaged)),
                   dst = newtex(td2d(MTLPixelFormatRGBA8Unorm, W, H, NO, u, MTLStorageModeManaged));
    uint8_t P[W * H * 4], G[W * H * 4];
    for (int i = 0; i < W * H * 4; i++)
        P[i] = (i % 4 == 3) ? 200 : (uint8_t)rnd();
    [src replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:P bytesPerRow:W * 4];
    uint8_t sub[20 * 28 * 4];
    [src getBytes:sub bytesPerRow:20 * 4 fromRegion:MTLRegionMake2D(10, 12, 20, 28) mipmapLevel:0];
    for (int y = 0; y < 28; y++)
        CHECK(!memcmp(sub + y * 80, P + ((y + 12) * W + 10) * 4, 80), "CPU replaceRegion->getBytes sub-region row %d mismatch", y);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:mkcps(l, @"inv")];
    [e setTexture:src atIndex:0];
    [e setTexture:dst atIndex:1];
    [e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be synchronizeResource:dst];
    [be endEncoding];
    waitcb(cb, "invert + synchronize");
    [dst getBytes:G bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    for (int i = 0; i < W * H * 4; i++) {
        int e2 = (i % 4 == 3) ? 200 : 255 - P[i];
        CHECK(abs(G[i] - e2) <= 1, "GPU write -> synchronizeResource -> getBytes byte %d expected %d got %d", i, e2, G[i]);
    }
    uint8_t patch[8 * 8 * 4];
    memset(patch, 0x5a, sizeof patch);
    [dst replaceRegion:MTLRegionMake2D(30, 30, 8, 8) mipmapLevel:0 withBytes:patch bytesPerRow:8 * 4];
    id<MTLBuffer> O = sbufv(W * H * 4, 0xee);
    run2d(mkcps(l, @"rd"), @[ dst, O ], W, H);
    const uint8_t *o = O.contents;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            for (int c = 0; c < 4; c++) {
                int in = x >= 30 && x < 38 && y >= 30 && y < 38, i = (y * W + x) * 4 + c;
                int e2 = in ? 0x5a : G[i];
                CHECK(o[i] == e2, "CPU replaceRegion after GPU write, GPU re-read (%d,%d) ch %d expected %d got %d", x, y, c, e2,
                      o[i]);
            }
    return okf("managed texture replaceRegion/getBytes/synchronizeResource round trips ok");
}

static int t_tex_cpu_shared(void)
{
    MTLTextureDescriptor *d = td2d(MTLPixelFormatRGBA8Unorm, 32, 32, NO, MTLTextureUsageShaderRead, MTLStorageModeShared);
    if (!gDev.hasUnifiedMemory)
        skipf("hasUnifiedMemory=NO: shared-storage (non-buffer) textures not valid on this device");
    id<MTLTexture> t = newtex(d);
    uint8_t P[32 * 32 * 4], G[32 * 32 * 4];
    for (int i = 0; i < (int)sizeof P; i++)
        P[i] = (uint8_t)rnd();
    [t replaceRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0 withBytes:P bytesPerRow:128];
    NSData *r = readtex(t, 0, 0, 4);
    CHECK(!memcmp(r.bytes, P, sizeof P), "shared texture replaceRegion -> GPU blit readback mismatch");
    [t getBytes:G bytesPerRow:128 fromRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0];
    CHECK(!memcmp(G, P, sizeof P), "shared texture getBytes mismatch");
    return okf("shared-storage texture replaceRegion/getBytes ok");
}

// ------------------------------------------------------------------ pixel formats
enum { FK_FLOAT, FK_UINT, FK_DEPTH, FK_DS, FK_BC1, FK_BC3 };
typedef struct {
    MTLPixelFormat f;
    int bpp, kind, writable;
    double tol;
} FmtInfo;

static double uf11(uint32_t b, int mbits)
{
    uint32_t e = b >> mbits, m = b & ((1u << mbits) - 1);
    if (e == 0)
        return ldexp((double)m, -14 - mbits);
    return ldexp(1.0 + (double)m / (1 << mbits), (int)e - 15);
}
static double s2l(double c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); }
static void genTexel(MTLPixelFormat f, uint8_t *p, int bpp)
{
    switch (f) {
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRGBA16Float:
        for (int c = 0; c < bpp / 2; c++) {
            uint16_t h = f2h(frand(-100, 100));
            memcpy(p + c * 2, &h, 2);
        }
        break;
    case MTLPixelFormatR32Float:
    case MTLPixelFormatRGBA32Float:
        for (int c = 0; c < bpp / 4; c++) {
            float v = frand(-1e4f, 1e4f);
            memcpy(p + c * 4, &v, 4);
        }
        break;
    case MTLPixelFormatRG11B10Float: {
        uint32_t r = ((rnd() % 31) << 6) | (rnd() & 63), g = ((rnd() % 31) << 6) | (rnd() & 63),
                 b = ((rnd() % 31) << 5) | (rnd() & 31), v = r | (g << 11) | (b << 22);
        memcpy(p, &v, 4);
        break;
    }
    default:
        for (int c = 0; c < bpp; c++)
            p[c] = (uint8_t)rnd();
    }
}
static void decodeTexel(MTLPixelFormat f, const uint8_t *p, double o[4])
{
    o[0] = o[1] = o[2] = 0;
    o[3] = 1;
    uint32_t v;
    float fl;
    switch (f) {
    case MTLPixelFormatRGBA8Unorm:
        for (int c = 0; c < 4; c++)
            o[c] = p[c] / 255.0;
        break;
    case MTLPixelFormatBGRA8Unorm:
        o[0] = p[2] / 255.0, o[1] = p[1] / 255.0, o[2] = p[0] / 255.0, o[3] = p[3] / 255.0;
        break;
    case MTLPixelFormatRGBA8Unorm_sRGB:
        for (int c = 0; c < 3; c++)
            o[c] = s2l(p[c] / 255.0);
        o[3] = p[3] / 255.0;
        break;
    case MTLPixelFormatR8Unorm: o[0] = p[0] / 255.0; break;
    case MTLPixelFormatRG8Unorm: o[0] = p[0] / 255.0, o[1] = p[1] / 255.0; break;
    case MTLPixelFormatR16Float: o[0] = h2f((uint16_t)(p[0] | p[1] << 8)); break;
    case MTLPixelFormatRGBA16Float:
        for (int c = 0; c < 4; c++)
            o[c] = h2f((uint16_t)(p[c * 2] | p[c * 2 + 1] << 8));
        break;
    case MTLPixelFormatR32Float: memcpy(&fl, p, 4), o[0] = fl; break;
    case MTLPixelFormatRGBA32Float:
        for (int c = 0; c < 4; c++)
            memcpy(&fl, p + c * 4, 4), o[c] = fl;
        break;
    case MTLPixelFormatRGBA16Unorm:
        for (int c = 0; c < 4; c++)
            o[c] = (p[c * 2] | p[c * 2 + 1] << 8) / 65535.0;
        break;
    case MTLPixelFormatRGB10A2Unorm:
        memcpy(&v, p, 4);
        o[0] = (v & 1023) / 1023.0, o[1] = ((v >> 10) & 1023) / 1023.0, o[2] = ((v >> 20) & 1023) / 1023.0, o[3] = (v >> 30) / 3.0;
        break;
    case MTLPixelFormatRG11B10Float:
        memcpy(&v, p, 4);
        o[0] = uf11(v & 0x7ff, 6), o[1] = uf11((v >> 11) & 0x7ff, 6), o[2] = uf11(v >> 22, 5);
        break;
    case MTLPixelFormatR32Uint: memcpy(&v, p, 4), o[0] = v; break;
    case MTLPixelFormatDepth32Float: memcpy(&fl, p, 4), o[0] = fl; break;
    default: break;
    }
}

static id<MTLLibrary> fmtLib(void)
{
    static id<MTLLibrary> l;
    if (!l)
        l = mklib(MSL(
            kernel void rdf(texture2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
                constexpr sampler sn(coord::pixel, filter::nearest, address::clamp_to_edge);
                uint w = t.get_width();
                o[(g.y * w + g.x) * 2] = t.read(g);
                o[(g.y * w + g.x) * 2 + 1] = t.sample(sn, float2(g) + 0.5f);
            }
            kernel void rdc(texture2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
                constexpr sampler sn(filter::nearest, address::clamp_to_edge);
                uint w = t.get_width();
                float2 uv = (float2(g) + 0.5f) / float2(w, t.get_height());
                o[(g.y * w + g.x) * 2] = t.sample(sn, uv, level(0.0f));
                o[(g.y * w + g.x) * 2 + 1] = t.read(g);
            }
            kernel void rdu(texture2d<uint> t [[texture(0)]], device uint4 *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
                o[g.y * t.get_width() + g.x] = t.read(g);
            }
            kernel void rdd(depth2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
                constexpr sampler sn(coord::pixel, filter::nearest, address::clamp_to_edge);
                uint w = t.get_width();
                o[(g.y * w + g.x) * 2] = float4(t.read(g));
                o[(g.y * w + g.x) * 2 + 1] = float4(t.sample(sn, float2(g) + 0.5f));
            }
            kernel void wrf(texture2d<float> t [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],
                            uint2 g [[thread_position_in_grid]]) { o.write(t.read(g), g); }
            kernel void wru(texture2d<uint> t [[texture(0)]], texture2d<uint, access::write> o [[texture(1)]],
                            uint2 g [[thread_position_in_grid]]) { o.write(t.read(g), g); }));
    return l;
}

static int fmt_test(FmtInfo fi)
{
    const int W = 16, H = 16;
    int bc = fi.kind == FK_BC1 || fi.kind == FK_BC3, dep = fi.kind == FK_DEPTH || fi.kind == FK_DS;
    if (bc && !gDev.supportsBCTextureCompression)
        skipf("supportsBCTextureCompression=NO");
    MTLTextureUsage u = MTLTextureUsageShaderRead | (fi.kind == FK_DS ? MTLTextureUsagePixelFormatView : 0);
    id<MTLTexture> t = newtex(td2d(fi.f, W, H, NO, u, dep ? MTLStorageModePrivate : MTLStorageModeManaged));
    NSUInteger bpr = W * fi.bpp, dataLen = W * H * fi.bpp;
    uint8_t data[W * H * 16], st[W * H];
    double exp4[W * H][4];
    if (bc) {
        uint8_t bc1[8] = { 0x00, 0xF8, 0x1F, 0x00, 0x00, 0x55, 0xAA, 0xFF }, blk[16];
        int bs = fi.kind == FK_BC1 ? 8 : 16, aidx[4] = { 0, 1, 2, 7 };
        if (fi.kind == FK_BC3) {
            uint64_t bits = 0;
            for (int p = 0; p < 16; p++)
                bits |= (uint64_t)aidx[p / 4] << (3 * p);
            blk[0] = 255;
            blk[1] = 0;
            for (int b = 0; b < 6; b++)
                blk[2 + b] = (uint8_t)(bits >> (8 * b));
            memcpy(blk + 8, bc1, 8);
        } else
            memcpy(blk, bc1, 8);
        for (int b = 0; b < (W / 4) * (H / 4); b++)
            memcpy(data + b * bs, blk, bs);
        bpr = (W / 4) * bs;
        double rgb[4][3] = { { 1, 0, 0 }, { 0, 0, 1 }, { 2 / 3.0, 0, 1 / 3.0 }, { 1 / 3.0, 0, 2 / 3.0 } },
               al[4] = { 1, 0, 6 / 7.0, 1 / 7.0 };
        for (int i = 0; i < W * H; i++) {
            int r = (i / W) % 4;
            for (int c = 0; c < 3; c++)
                exp4[i][c] = rgb[r][c];
            exp4[i][3] = fi.kind == FK_BC3 ? al[r] : 1;
        }
    } else {
        for (int i = 0; i < W * H; i++) {
            if (dep) {
                float d = frand(0, 1);
                memcpy(data + i * 4, &d, 4);
                st[i] = (uint8_t)rnd();
            } else
                genTexel(fi.f, data + i * fi.bpp, fi.bpp);
            decodeTexel(fi.kind == FK_DS ? MTLPixelFormatDepth32Float : fi.f, data + i * fi.bpp, exp4[i]);
        }
    }
    if (fi.kind == FK_DEPTH)
        uploado(t, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(W, H, 1), data, W * 4, W * H * 4, MTLBlitOptionNone);
    else if (fi.kind == FK_DS) {
        uploado(t, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(W, H, 1), data, W * 4, W * H * 4,
                MTLBlitOptionDepthFromDepthStencil);
        uploado(t, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(W, H, 1), st, W, W * H, MTLBlitOptionStencilFromDepthStencil);
    } else
        [t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:data bytesPerRow:bpr];
    // shader read (+ nearest sample)
    if (fi.kind == FK_UINT) {
        id<MTLBuffer> O = sbufv(W * H * 16, 0xee);
        run2d(mkcps(fmtLib(), @"rdu"), @[ t, O ], W, H);
        const uint32_t *o = O.contents;
        for (int i = 0; i < W * H; i++)
            CHECK(o[i * 4] == (uint32_t)exp4[i][0] && o[i * 4 + 1] == 0 && o[i * 4 + 2] == 0 && o[i * 4 + 3] == 1,
                  "texel %d read expected (%u,0,0,1) got (%u,%u,%u,%u)", i, (uint32_t)exp4[i][0], o[i * 4], o[i * 4 + 1],
                  o[i * 4 + 2], o[i * 4 + 3]);
    } else {
        id<MTLBuffer> O = sbufv(W * H * 32, 0xee);
        run2d(mkcps(fmtLib(), dep ? @"rdd" : bc ? @"rdc" : @"rdf"), @[ t, O ], W, H);
        const float *o = O.contents;
        int nch = dep ? 1 : 4, nbad = 0, first = -1, fm = 0, fc = 0;
        double maxerr = 0;
        for (int i = 0; i < W * H; i++)
            for (int m = 0; m < 2; m++)
                for (int c = 0; c < nch; c++) {
                    double err = fabs(o[i * 8 + m * 4 + c] - exp4[i][c]);
                    maxerr = fmax(maxerr, err);
                    if (!fnear(o[i * 8 + m * 4 + c], exp4[i][c], fi.tol ? 0 : 1e-7, fi.tol)) {
                        if (first < 0)
                            first = i, fm = m, fc = c;
                        nbad++;
                    }
                }
        if (first >= 0) {
            int i = first, m = fm, c = fc;
            failf("%d/%d values out of tol %g (max abs err %.3g = %.2f 8-bit steps); first: texel %d %s ch %d expected %.9g "
                  "got %.9g (all: %g,%g,%g,%g)",
                  nbad, W * H * 2 * nch, fi.tol, maxerr, maxerr * 255, i, m ? (bc ? "read" : "sample") : (bc ? "sample" : "read"),
                  c, exp4[i][c], o[i * 8 + m * 4 + c], o[i * 8 + m * 4], o[i * 8 + m * 4 + 1], o[i * 8 + m * 4 + 2],
                  o[i * 8 + m * 4 + 3]);
        }
    }
    NSString *extra = @"";
    if (fi.kind == FK_DS) {
        NSData *dd = readtexo(t, 0, 0, 4, MTLBlitOptionDepthFromDepthStencil),
               *sd = readtexo(t, 0, 0, 1, MTLBlitOptionStencilFromDepthStencil);
        CHECK(!memcmp(dd.bytes, data, W * H * 4), "blit depth readback (DepthFromDepthStencil) mismatch");
        CHECK(!memcmp(sd.bytes, st, W * H), "blit stencil readback (StencilFromDepthStencil) mismatch: [0]=%u want %u",
              ((const uint8_t *)sd.bytes)[0], st[0]);
        id<MTLTexture> sv = [t newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        CHECK(sv, "X32_Stencil8 view returned nil");
        id<MTLBuffer> O = sbufv(W * H * 16, 0xee);
        run2d(mkcps(fmtLib(), @"rdu"), @[ sv, O ], W, H);
        const uint32_t *o = O.contents;
        for (int i = 0; i < W * H; i++)
            CHECK(o[i * 4] == st[i], "stencil view texel %d expected %u got (%u,%u,%u,%u)", i, st[i], o[i * 4], o[i * 4 + 1],
                  o[i * 4 + 2], o[i * 4 + 3]);
        extra = @", stencil via blit + X32_Stencil8 view ok";
    } else if (fi.kind == FK_DEPTH) {
        NSData *dd = readtex(t, 0, 0, 4);
        CHECK(!memcmp(dd.bytes, data, W * H * 4), "blit depth readback mismatch");
    }
    if (fi.writable) {
        id<MTLTexture> t2 = newtex(td2d(fi.f, W, H, NO, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                                        MTLStorageModeManaged));
        id<MTLCommandBuffer> cb = [gQ commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:mkcps(fmtLib(), fi.kind == FK_UINT ? @"wru" : @"wrf")];
        [e setTexture:t atIndex:0];
        [e setTexture:t2 atIndex:1];
        [e dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [e endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be synchronizeResource:t2];
        [be endEncoding];
        waitcb(cb, "shader write round trip");
        uint8_t back[W * H * 16];
        [t2 getBytes:back bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        for (int i = 0; i < W * H; i++)
            if (memcmp(back + i * fi.bpp, data + i * fi.bpp, fi.bpp)) {
                char a[80] = "", b[80] = "";
                for (int k = 0; k < fi.bpp && k < 16; k++) {
                    sprintf(a + strlen(a), "%02x", data[i * fi.bpp + k]);
                    sprintf(b + strlen(b), "%02x", back[i * fi.bpp + k]);
                }
                failf("shader-write round trip texel %d: wrote %s read back %s", i, a, b);
            }
        extra = @", shader write round trip + getBytes exact";
    }
    return okf("16x16 %s: upload, read%s ok%s", dep ? "blit-upload" : "replaceRegion", fi.kind == FK_UINT ? "" : "+sample",
               extra.UTF8String);
}
#define FMT(fn, F, bpp, kind, wr, tol)                                                                                  \
    static int t_fmt_##fn(void) { return fmt_test((FmtInfo){ MTLPixelFormat##F, bpp, kind, wr, tol }); }
FMT(rgba8unorm, RGBA8Unorm, 4, FK_FLOAT, 1, 2e-4)
FMT(bgra8unorm, BGRA8Unorm, 4, FK_FLOAT, 1, 2e-4)
FMT(rgba8unorm_srgb, RGBA8Unorm_sRGB, 4, FK_FLOAT, 0, 3e-3)
FMT(r8unorm, R8Unorm, 1, FK_FLOAT, 1, 2e-4)
FMT(rg8unorm, RG8Unorm, 2, FK_FLOAT, 1, 2e-4)
FMT(r16float, R16Float, 2, FK_FLOAT, 1, 0)
FMT(rgba16float, RGBA16Float, 8, FK_FLOAT, 1, 0)
FMT(r32float, R32Float, 4, FK_FLOAT, 1, 0)
FMT(rgba32float, RGBA32Float, 16, FK_FLOAT, 1, 0)
FMT(r32uint, R32Uint, 4, FK_UINT, 1, 0)
FMT(rgba16unorm, RGBA16Unorm, 8, FK_FLOAT, 1, 2e-5)
FMT(rgb10a2unorm, RGB10A2Unorm, 4, FK_FLOAT, 1, 2e-4)
FMT(rg11b10float, RG11B10Float, 4, FK_FLOAT, 1, 0)
FMT(depth32float, Depth32Float, 4, FK_DEPTH, 0, 0)
FMT(depth32float_stencil8, Depth32Float_Stencil8, 4, FK_DS, 0, 0)
FMT(bc1, BC1_RGBA, 8, FK_BC1, 0, 0.02)
FMT(bc3, BC3_RGBA, 16, FK_BC3, 0, 0.02)

// ------------------------------------------------------------------ render helpers
typedef struct {
    float x, y, z, w;
} F4;
static F4 f4(float x, float y, float z, float w) { return (F4){ x, y, z, w }; }
static F4 ndc(float W, float H, float px, float py, float z) { return f4(px / W * 2 - 1, 1 - py / H * 2, z, 1); }
// 6 vertices (TL,TR,BL / TR,BR,BL) of a pixel-space rect
static void quadPx(F4 *v, float W, float H, float x0, float y0, float x1, float y1, float z)
{
    F4 tl = ndc(W, H, x0, y0, z), tr = ndc(W, H, x1, y0, z), bl = ndc(W, H, x0, y1, z), br = ndc(W, H, x1, y1, z);
    v[0] = tl, v[1] = tr, v[2] = bl, v[3] = tr, v[4] = br, v[5] = bl;
}
static void quad4Px(F4 *v, float W, float H, float x0, float y0, float x1, float y1, float z)
{
    v[0] = ndc(W, H, x0, y0, z), v[1] = ndc(W, H, x1, y0, z), v[2] = ndc(W, H, x0, y1, z), v[3] = ndc(W, H, x1, y1, z);
}
// (ndc.x, ndc.y, u, v) for vs_uv
static void uvQuadPx(F4 *v, float W, float H, float x0, float y0, float x1, float y1, float u0, float v0, float u1, float v1)
{
    F4 tl = ndc(W, H, x0, y0, 0), tr = ndc(W, H, x1, y0, 0), bl = ndc(W, H, x0, y1, 0), br = ndc(W, H, x1, y1, 0);
    tl.z = u0, tl.w = v0, tr.z = u1, tr.w = v0, bl.z = u0, bl.w = v1, br.z = u1, br.w = v1;
    v[0] = tl, v[1] = tr, v[2] = bl, v[3] = tr, v[4] = br, v[5] = bl;
}
static void fillc(F4 *c, int n, F4 col)
{
    for (int i = 0; i < n; i++)
        c[i] = col;
}
#define RED f4(1, 0, 0, 1)
#define GREEN f4(0, 1, 0, 1)
#define BLUE f4(0, 0, 1, 1)
#define WHITE f4(1, 1, 1, 1)
static const MTLClearColor kBlack = { 0, 0, 0, 1 };

static NSString *const kRSrc = MSL(
    struct V { float4 pos [[position]]; float4 col; float2 uv; };
    vertex V vs_basic(uint vid [[vertex_id]], constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]]) {
        V o;
        o.pos = p[vid];
        o.col = c[vid];
        o.uv = float2(p[vid].x * 0.5f + 0.5f, 0.5f - p[vid].y * 0.5f);
        return o;
    }
    vertex V vs_uv(uint vid [[vertex_id]], constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]]) {
        V o;
        o.pos = float4(p[vid].xy, 0.0f, 1.0f);
        o.uv = p[vid].zw;
        o.col = c[vid];
        return o;
    }
    vertex V vs_inst(uint vid [[vertex_id]], uint iid [[instance_id]], constant float4 *p [[buffer(0)]],
                     constant float4 *c [[buffer(1)]], constant float4 *off [[buffer(2)]]) {
        V o;
        o.pos = p[vid] + float4(off[iid].xy, 0.0f, 0.0f);
        o.col = c[iid];
        o.uv = 0.0f;
        return o;
    }
    vertex V vs_base(uint vid [[vertex_id]], uint iid [[instance_id]], uint bv [[base_vertex]], uint bi [[base_instance]],
                     constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]], constant float4 *off [[buffer(2)]]) {
        V o;
        o.pos = p[vid] + float4(off[iid].xy, 0.0f, 0.0f);
        o.col = float4(c[iid].rg, float(bv * 10u + bi) / 255.0f, 1.0f);
        o.uv = 0.0f;
        return o;
    }
    fragment float4 fs_col(V in [[stage_in]]) { return in.col; }
    fragment float4 fs_face(V in [[stage_in]], bool ff [[front_facing]]) {
        return ff ? float4(0.0f, 1.0f, 0.0f, 1.0f) : float4(1.0f, 0.0f, 0.0f, 1.0f);
    }
    fragment float4 fs_tex(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return t.sample(s, in.uv);
    }
    fragment float4 fs_tex_lod(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        return t.sample(s, in.uv, level(in.col.x));
    }
    fragment float4 fs_tex_rep(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
        constexpr sampler s(filter::nearest, address::repeat);
        return t.sample(s, in.uv);
    }
    fragment float4 fs_inv(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
        float4 c = t.read(uint2(in.pos.xy));
        return float4(1.0f - c.rgb, 1.0f);
    }
    fragment float4 fs_cmp(V in [[stage_in]], depth2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
        float v = t.sample_compare(s, in.uv, in.col.x);
        return float4(v, v, v, 1.0f);
    }
    struct Pt { float4 pos [[position]]; float4 col; float sz [[point_size]]; };
    vertex Pt vs_pt(uint vid [[vertex_id]], constant float4 *p [[buffer(0)]], constant float4 *c [[buffer(1)]]) {
        Pt o;
        o.pos = p[vid];
        o.col = c[vid];
        o.sz = 4.0f;
        return o;
    }
    fragment float4 fs_pt(Pt in [[stage_in]]) { return in.col; }
    struct MRT { float4 c0 [[color(0)]]; float c1 [[color(1)]]; half4 c2 [[color(2)]]; uint c3 [[color(3)]]; };
    fragment MRT fs_mrt(V in [[stage_in]]) {
        MRT o;
        o.c0 = float4(0.25f, 0.5f, 0.75f, 1.0f);
        o.c1 = in.pos.x;
        o.c2 = half4(-1.5h, 2.25h, 100.0h, 0.5h);
        o.c3 = uint(in.pos.x) * 1000u + uint(in.pos.y);
        return o;
    }
    fragment float4 fs_side(V in [[stage_in]], device atomic_uint *cnt [[buffer(0)]], device uint *mark [[buffer(1)]]) {
        if (in.pos.x < 32.0f) {
            discard_fragment();
        } else {
            atomic_fetch_add_explicit(cnt, 1u, memory_order_relaxed);
            mark[uint(in.pos.y) * 64u + uint(in.pos.x)] = 1u;
        }
        return float4(0.0f, 1.0f, 0.0f, 1.0f);
    }
    fragment void fs_mark(V in [[stage_in]], device atomic_uint *cnt [[buffer(0)]], device uint *mark [[buffer(1)]]) {
        atomic_fetch_add_explicit(cnt, 1u, memory_order_relaxed);
        mark[uint(in.pos.y) * 64u + uint(in.pos.x)] = 1u + uint(in.pos.x);
    }
    struct VI { float2 pos [[attribute(0)]]; float4 col [[attribute(1)]]; float3 off [[attribute(2)]]; };
    vertex V vs_vd(VI in [[stage_in]]) {
        V o;
        o.pos = float4(in.pos + in.off.xy, in.off.z, 1.0f);
        o.col = in.col;
        o.uv = 0.0f;
        return o;
    }
    struct VL { float4 pos [[position]]; float4 col; uint layer [[render_target_array_index]]; };
    vertex VL vs_layer(uint vid [[vertex_id]], uint iid [[instance_id]], constant float4 *p [[buffer(0)]],
                       constant float4 *c [[buffer(1)]]) {
        VL o;
        o.pos = p[vid];
        o.col = c[iid];
        o.layer = iid;
        return o;
    }
    fragment float4 fs_layer(VL in [[stage_in]]) { return in.col; });

static id<MTLLibrary> rlib(void)
{
    static id<MTLLibrary> l;
    if (!l)
        l = mklib(kRSrc);
    return l;
}
static MTLRenderPipelineDescriptor *rpd(NSString *vs, NSString *fs, MTLPixelFormat f)
{
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = mkfn(rlib(), vs);
    d.fragmentFunction = fs ? mkfn(rlib(), fs) : nil;
    d.colorAttachments[0].pixelFormat = f;
    return d;
}
static id<MTLRenderPipelineState> simplePS(NSString *vs, NSString *fs)
{
    return mkrps(rpd(vs, fs, MTLPixelFormatRGBA8Unorm), [NSString stringWithFormat:@"%@/%@", vs, fs].UTF8String);
}
static id<MTLTexture> mkrt(MTLPixelFormat f, int W, int H)
{
    return newtex(td2d(f, W, H, NO, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, MTLStorageModePrivate));
}
static MTLRenderPassDescriptor *passFor(id<MTLTexture> rt, MTLClearColor cc)
{
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rt;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = cc;
    return rp;
}
typedef void (^DrawBlk)(id<MTLRenderCommandEncoder> e);
static void drawPass(MTLRenderPassDescriptor *rp, DrawBlk blk)
{
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    CHECK(re, "renderCommandEncoderWithDescriptor returned nil");
    blk(re);
    [re endEncoding];
    waitcb(cb, "render");
}
static NSData *render8(id<MTLRenderPipelineState> ps, int W, int H, MTLClearColor cc, DrawBlk blk)
{
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H);
    drawPass(passFor(rt, cc), ^(id<MTLRenderCommandEncoder> e) {
        if (ps)
            [e setRenderPipelineState:ps];
        blk(e);
    });
    return readtex(rt, 0, 0, 4);
}
static void vbytes(id<MTLRenderCommandEncoder> e, const void *p, size_t len, int idx) { [e setVertexBytes:p length:len atIndex:idx]; }
static const uint8_t *PX(NSData *d, int W, int x, int y) { return (const uint8_t *)d.bytes + ((size_t)y * W + x) * 4; }
static int pxok(const uint8_t *p, int r, int g, int b, int a, int tol)
{
    int e[4] = { r, g, b, a };
    for (int c = 0; c < 4; c++)
        if (e[c] >= 0 && abs(p[c] - e[c]) > tol)
            return 0;
    return 1;
}
static void expectPx(NSData *d, int W, int x, int y, int r, int g, int b, int a, int tol, const char *what)
{
    const uint8_t *p = PX(d, W, x, y);
    CHECK(pxok(p, r, g, b, a, tol), "%s: pixel (%d,%d) expected %d,%d,%d,%d got %u,%u,%u,%u", what, x, y, r, g, b, a, p[0],
          p[1], p[2], p[3]);
}
// checks the interior [x0+1, x1-1) x [y0+1, y1-1)
static void expectRect(NSData *d, int W, int x0, int y0, int x1, int y1, int r, int g, int b, int a, int tol, const char *what)
{
    for (int y = y0 + 1; y < y1 - 1; y++)
        for (int x = x0 + 1; x < x1 - 1; x++)
            expectPx(d, W, x, y, r, g, b, a, tol, what);
}

// ------------------------------------------------------------------ render tests
static int draw_indexed(BOOL u32)
{
    const int W = 64, H = 64;
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    F4 v[8], c[8];
    quad4Px(v, W, H, 4, 4, 28, 60, 0.5f);
    quad4Px(v + 4, W, H, 36, 4, 60, 60, 0.5f);
    fillc(c, 4, RED);
    fillc(c + 4, 4, GREEN);
    uint32_t idx[16] = { 9, 9, 9, 9, 0, 1, 2, 1, 3, 2, 4, 5, 6, 5, 7, 6 };
    uint16_t idx16[16];
    for (int i = 0; i < 16; i++)
        idx16[i] = (uint16_t)idx[i];
    id<MTLBuffer> ib = u32 ? sbufd(idx, sizeof idx) : sbufd(idx16, sizeof idx16);
    F4 *vp = v, *cp = c;
    NSData *d = render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, 8 * sizeof(F4), 0);
        vbytes(e, cp, 8 * sizeof(F4), 1);
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:12
                       indexType:u32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                     indexBuffer:ib
               indexBufferOffset:u32 ? 16 : 8];
    });
    expectRect(d, W, 4, 4, 28, 60, 255, 0, 0, 255, 1, "quad A (indices 0-3)");
    expectRect(d, W, 36, 4, 60, 60, 0, 255, 0, 255, 1, "quad B (indices 4-7)");
    expectRect(d, W, 28, 0, 36, 64, 0, 0, 0, 255, 0, "gap");
    expectRect(d, W, 0, 59, 64, 64, 0, 0, 0, 255, 0, "bottom");
    return okf("drawIndexedPrimitives %s with index buffer offset ok", u32 ? "UInt32" : "UInt16");
}
static int t_draw_indexed_u16(void) { return draw_indexed(NO); }
static int t_draw_indexed_u32(void) { return draw_indexed(YES); }

static const F4 kQOff[4] = { { 0, 0, 0, 0 }, { 1, 0, 0, 0 }, { 0, -1, 0, 0 }, { 1, -1, 0, 0 } };
static int t_draw_instanced(void)
{
    const int W = 64, H = 64;
    id<MTLRenderPipelineState> ps = simplePS(@"vs_inst", @"fs_col");
    F4 v[6], col[4] = { RED, GREEN, BLUE, WHITE };
    quadPx(v, W, H, 4, 4, 28, 28, 0.5f);
    F4 *vp = v, *cp = col;
    NSData *d = render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, 6 * sizeof(F4), 0);
        vbytes(e, cp, 4 * sizeof(F4), 1);
        vbytes(e, kQOff, 4 * sizeof(F4), 2);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:4];
    });
    for (int q = 0; q < 4; q++) {
        int x0 = 4 + 32 * (q & 1), y0 = 4 + 32 * (q >> 1);
        expectRect(d, W, x0, y0, x0 + 24, y0 + 24, (int)(col[q].x * 255), (int)(col[q].y * 255), (int)(col[q].z * 255), 255, 1,
                   "instance");
    }
    expectRect(d, W, 28, 0, 36, 64, 0, 0, 0, 255, 0, "gap");
    return okf("4 instances with [[instance_id]] ok");
}

static int t_draw_base_vertex_instance(void)
{
    const int W = 64, H = 64;
    id<MTLRenderPipelineState> ps = simplePS(@"vs_base", @"fs_col");
    F4 v[8], v6[6], col[4] = { WHITE, RED, GREEN, f4(1, 1, 0, 1) };
    for (int i = 0; i < 4; i++)
        v[i] = f4(5, 5, 0.5f, 1);  // junk, off-screen
    quad4Px(v + 4, W, H, 4, 4, 28, 28, 0.5f);
    quadPx(v6, W, H, 4, 4, 28, 28, 0.5f);
    uint16_t idx[6] = { 0, 1, 2, 1, 3, 2 };
    id<MTLBuffer> ib = sbufd(idx, sizeof idx);
    F4 *vp = v, *v6p = v6, *cp = col;
    NSData *d = render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, 8 * sizeof(F4), 0);
        vbytes(e, cp, 4 * sizeof(F4), 1);
        vbytes(e, kQOff, 4 * sizeof(F4), 2);
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:6 indexType:MTLIndexTypeUInt16 indexBuffer:ib
               indexBufferOffset:0 instanceCount:2 baseVertex:4 baseInstance:1];
        vbytes(e, v6p, 6 * sizeof(F4), 0);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:1 baseInstance:3];
    });
    expectRect(d, W, 4, 4, 28, 28, 0, 0, 0, 255, 0, "quadrant 0 (instance 0 must not draw)");
    expectRect(d, W, 36, 4, 60, 28, 255, 0, 41, 255, 1, "quadrant 1 (indexed, baseVertex 4, baseInstance 1; B=bv*10+bi)");
    expectRect(d, W, 4, 36, 28, 60, 0, 255, 41, 255, 1, "quadrant 2 (instance 2)");
    expectRect(d, W, 36, 36, 60, 60, 255, 255, -1, 255, 1, "quadrant 3 (non-indexed baseInstance 3)");
    return okf("baseVertex/baseInstance + [[base_vertex]]/[[base_instance]] ok");
}

static int t_vertex_descriptor(void)
{
    const int W = 64, H = 64;
    struct VD {
        float x, y;
        uint8_t c[4];
    } vb[6];
    _Static_assert(sizeof(struct VD) == 12, "VD");
    F4 q[6];
    quadPx(q, W, H, 4, 4, 28, 28, 0);
    for (int i = 0; i < 6; i++) {
        vb[i].x = q[i].x;
        vb[i].y = q[i].y;
        vb[i].c[0] = 255, vb[i].c[1] = 128, vb[i].c[2] = 0, vb[i].c[3] = 255;
    }
    float inst[4 + 6] = { 9, 9, 9, 9, 0, 0, 0.5f, 1, -1, 0.5f };
    id<MTLBuffer> vbuf = sbufd(vb, sizeof vb), ibuf = sbufd(inst, sizeof inst);
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2;
    vd.attributes[0].offset = 0;
    vd.attributes[0].bufferIndex = 0;
    vd.attributes[1].format = MTLVertexFormatUChar4Normalized;
    vd.attributes[1].offset = 8;
    vd.attributes[1].bufferIndex = 0;
    vd.attributes[2].format = MTLVertexFormatFloat3;
    vd.attributes[2].offset = 0;
    vd.attributes[2].bufferIndex = 1;
    vd.layouts[0].stride = 12;
    vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
    vd.layouts[1].stride = 12;
    vd.layouts[1].stepFunction = MTLVertexStepFunctionPerInstance;
    vd.layouts[1].stepRate = 1;
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_vd", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.vertexDescriptor = vd;
    id<MTLRenderPipelineState> ps = mkrps(pd, "vertex descriptor");
    NSData *d = render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        [e setVertexBuffer:vbuf offset:0 atIndex:0];
        [e setVertexBuffer:ibuf offset:16 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:2];
    });
    expectRect(d, W, 4, 4, 28, 28, 255, 128, 0, 255, 1, "instance 0");
    expectRect(d, W, 36, 36, 60, 60, 255, 128, 0, 255, 1, "instance 1 (per-instance float3 offset)");
    expectRect(d, W, 36, 4, 60, 28, 0, 0, 0, 255, 0, "empty quadrant");
    return okf("[[stage_in]] float2 + uchar4normalized + per-instance float3 (buffer offset 16) ok");
}

static id<MTLDepthStencilState> dss(MTLCompareFunction f, BOOL write)
{
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = f;
    dd.depthWriteEnabled = write;
    id<MTLDepthStencilState> s = [gDev newDepthStencilStateWithDescriptor:dd];
    CHECK(s, "newDepthStencilStateWithDescriptor returned nil");
    return s;
}

static int t_depth_test(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H), dt = mkrt(MTLPixelFormatDepth32Float, W, H);
    MTLRenderPassDescriptor *rp = passFor(rt, kBlack);
    rp.depthAttachment.texture = dt;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> ps = mkrps(pd, "depth");
    id<MTLDepthStencilState> ds = dss(MTLCompareFunctionLess, YES);
    F4 v[18], c[18];
    quadPx(v, W, H, 0, 0, 48, 56, 0.5f);
    quadPx(v + 6, W, H, 16, 0, 64, 56, 0.7f);
    quadPx(v + 12, W, H, 24, 16, 40, 48, 0.3f);
    fillc(c, 6, RED);
    fillc(c + 6, 6, GREEN);
    fillc(c + 12, 6, BLUE);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        [e setDepthStencilState:ds];
        vbytes(e, vp, sizeof(F4) * 18, 0);
        vbytes(e, cp, sizeof(F4) * 18, 1);
        for (int k = 0; k < 3; k++)
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:k * 6 vertexCount:6];
    });
    NSData *d = readtex(rt, 0, 0, 4), *dd = readtex(dt, 0, 0, 4);
    expectRect(d, W, 0, 0, 16, 56, 255, 0, 0, 255, 1, "A only");
    expectRect(d, W, 16, 0, 48, 16, 255, 0, 0, 255, 1, "A(z.5) over B(z.7)");
    expectRect(d, W, 48, 0, 64, 56, 0, 255, 0, 255, 1, "B only");
    expectRect(d, W, 24, 16, 40, 48, 0, 0, 255, 255, 1, "C(z.3) in front");
    expectRect(d, W, 0, 56, 64, 64, 0, 0, 0, 255, 0, "uncovered");
    const float *z = dd.bytes;
    struct {
        int x, y;
        float z;
    } pts[] = { { 8, 8, 0.5f }, { 56, 8, 0.7f }, { 32, 32, 0.3f }, { 32, 60, 1.0f }, { 20, 50, 0.5f } };
    for (int i = 0; i < 5; i++)
        CHECK(fabsf(z[pts[i].y * W + pts[i].x] - pts[i].z) < 1e-5f, "depth at (%d,%d) expected %g got %g", pts[i].x, pts[i].y,
              pts[i].z, z[pts[i].y * W + pts[i].x]);
    return okf("Depth32Float Less + write, 3 overlapping quads, depth readback ok");
}

static int t_depth_clear_value(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H), dt = mkrt(MTLPixelFormatDepth32Float, W, H);
    MTLRenderPassDescriptor *rp = passFor(rt, kBlack);
    rp.depthAttachment.texture = dt;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 0.25;
    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> ps = mkrps(pd, "depth");
    id<MTLDepthStencilState> ds = dss(MTLCompareFunctionLess, YES);
    F4 v[12], c[12];
    quadPx(v, W, H, 0, 0, 64, 64, 0.5f);
    quadPx(v + 6, W, H, 16, 16, 48, 48, 0.1f);
    fillc(c, 6, RED);
    fillc(c + 6, 6, GREEN);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        [e setDepthStencilState:ds];
        vbytes(e, vp, sizeof(F4) * 12, 0);
        vbytes(e, cp, sizeof(F4) * 12, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:12];
    });
    NSData *d = readtex(rt, 0, 0, 4);
    expectRect(d, W, 0, 0, 64, 16, 0, 0, 0, 255, 0, "z=0.5 must fail against clearDepth 0.25");
    expectRect(d, W, 16, 16, 48, 48, 0, 255, 0, 255, 1, "z=0.1 passes");
    return okf("clearDepth 0.25 honoured, depth storeAction DontCare ok");
}

static int t_stencil_test(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H), ds = mkrt(MTLPixelFormatDepth32Float_Stencil8, W, H);
    MTLRenderPassDescriptor *rp = passFor(rt, kBlack);
    rp.depthAttachment.texture = ds;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.texture = ds;
    rp.stencilAttachment.loadAction = MTLLoadActionClear;
    rp.stencilAttachment.clearStencil = 0;
    rp.stencilAttachment.storeAction = MTLStoreActionStore;
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.depthAttachmentPixelFormat = pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    id<MTLRenderPipelineState> psB = mkrps(pd, "stencil B");
    pd.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
    id<MTLRenderPipelineState> psA = mkrps(pd, "stencil A (no color writes)");
    MTLStencilDescriptor *sa = [MTLStencilDescriptor new], *sb = [MTLStencilDescriptor new];
    sa.stencilCompareFunction = MTLCompareFunctionAlways;
    sa.depthStencilPassOperation = MTLStencilOperationReplace;
    sb.stencilCompareFunction = MTLCompareFunctionEqual;
    sb.depthStencilPassOperation = MTLStencilOperationKeep;
    MTLDepthStencilDescriptor *da = [MTLDepthStencilDescriptor new], *db = [MTLDepthStencilDescriptor new];
    da.depthCompareFunction = db.depthCompareFunction = MTLCompareFunctionAlways;
    da.frontFaceStencil = da.backFaceStencil = sa;
    db.frontFaceStencil = db.backFaceStencil = sb;
    id<MTLDepthStencilState> dsa = [gDev newDepthStencilStateWithDescriptor:da], dsb = [gDev newDepthStencilStateWithDescriptor:db];
    F4 v[12], c[12];
    quadPx(v, W, H, 0, 0, 32, 64, 0.5f);
    quadPx(v + 6, W, H, 0, 0, 64, 64, 0.5f);
    fillc(c, 6, WHITE);
    fillc(c + 6, 6, BLUE);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, sizeof(F4) * 12, 0);
        vbytes(e, cp, sizeof(F4) * 12, 1);
        [e setStencilReferenceValue:1];
        [e setRenderPipelineState:psA];
        [e setDepthStencilState:dsa];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        [e setRenderPipelineState:psB];
        [e setDepthStencilState:dsb];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:6 vertexCount:6];
    });
    NSData *d = readtex(rt, 0, 0, 4), *sd = readtexo(ds, 0, 0, 1, MTLBlitOptionStencilFromDepthStencil);
    expectRect(d, W, 0, 0, 32, 64, 0, 0, 255, 255, 1, "stencil==1 region");
    expectRect(d, W, 32, 0, 64, 64, 0, 0, 0, 255, 0, "stencil==0 region (must be rejected)");
    const uint8_t *s = sd.bytes;
    CHECK(s[10 * W + 10] == 1 && s[10 * W + 50] == 0, "stencil readback left=%u right=%u (expected 1/0)", s[10 * W + 10],
          s[10 * W + 50]);
    return okf("stencil replace (color writes masked) then stencil-equal draw ok");
}

static int blend_test(const char *name, void (^cfg)(MTLRenderPipelineColorAttachmentDescriptor *), MTLClearColor cc, F4 col,
                      int nq, const int *rects, const int (*expect)[4], int tol, DrawBlk extra)
{
    const int W = 64, H = 64;
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    cfg(pd.colorAttachments[0]);
    id<MTLRenderPipelineState> ps = mkrps(pd, name);
    F4 v[12], c[12];
    for (int q = 0; q < nq; q++)
        quadPx(v + q * 6, W, H, rects[q * 4], rects[q * 4 + 1], rects[q * 4 + 2], rects[q * 4 + 3], 0.5f);
    fillc(c, 12, col);
    F4 *vp = v, *cp = c;
    NSData *d = render8(ps, W, H, cc, ^(id<MTLRenderCommandEncoder> e) {
        if (extra)
            extra(e);
        vbytes(e, vp, sizeof(F4) * 12, 0);
        vbytes(e, cp, sizeof(F4) * 12, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nq * 6];
    });
    // probe points: (2,2) background, (20,20) quad 0 [only], (50,50) quad 1 only, (32,32) overlap
    int probes[4][2] = { { 2, 2 }, { 12, 12 }, { 50, 50 }, { 32, 32 } };
    for (int i = 0; i < (nq > 1 ? 4 : 2); i++)
        expectPx(d, W, probes[i][0], probes[i][1], expect[i][0], expect[i][1], expect[i][2], expect[i][3], tol, name);
    return okf("%s ok", name);
}
static int t_blend_alpha(void)
{
    int rects[4] = { 8, 8, 40, 40 }, ex[2][4] = { { 0, 0, 255, 255 }, { 64, 0, 191, 255 } };
    return blend_test("alpha blend (srcA, 1-srcA)", ^(MTLRenderPipelineColorAttachmentDescriptor *a) {
        a.blendingEnabled = YES;
        a.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        a.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        a.sourceAlphaBlendFactor = MTLBlendFactorOne;
        a.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }, MTLClearColorMake(0, 0, 1, 1), f4(1, 0, 0, 0.25f), 1, rects, ex, 2, nil);
}
static int t_blend_additive(void)
{
    int rects[8] = { 8, 8, 40, 40, 24, 24, 56, 56 },
        ex[4][4] = { { 51, 51, 51, 255 }, { 128, 77, 51, 255 }, { 128, 77, 51, 255 }, { 204, 102, 51, 255 } };
    return blend_test("additive blend (one, one)", ^(MTLRenderPipelineColorAttachmentDescriptor *a) {
        a.blendingEnabled = YES;
        a.sourceRGBBlendFactor = a.destinationRGBBlendFactor = MTLBlendFactorOne;
        a.sourceAlphaBlendFactor = a.destinationAlphaBlendFactor = MTLBlendFactorOne;
    }, MTLClearColorMake(0.2, 0.2, 0.2, 1), f4(0.3f, 0.1f, 0, 0), 2, rects, ex, 2, nil);
}
static int t_blend_constant(void)
{
    int rects[4] = { 8, 8, 40, 40 }, ex[2][4] = { { 0, 0, 255, 255 }, { 128, 128, 128, 255 } };
    return blend_test("blend color constant (setBlendColor 0.5)", ^(MTLRenderPipelineColorAttachmentDescriptor *a) {
        a.blendingEnabled = YES;
        a.sourceRGBBlendFactor = MTLBlendFactorBlendColor;
        a.destinationRGBBlendFactor = MTLBlendFactorOneMinusBlendColor;
        a.sourceAlphaBlendFactor = MTLBlendFactorOne;
        a.destinationAlphaBlendFactor = MTLBlendFactorZero;
    }, MTLClearColorMake(0, 0, 1, 1), f4(1, 1, 0, 1), 1, rects, ex, 2, ^(id<MTLRenderCommandEncoder> e) {
        [e setBlendColorRed:0.5f green:0.5f blue:0.5f alpha:0.5f];
    });
}
static int t_color_write_mask(void)
{
    int rects[4] = { 8, 8, 40, 40 }, ex[2][4] = { { 0, 128, 128, 255 }, { 255, 128, 128, 128 } };
    return blend_test("color write mask R|A", ^(MTLRenderPipelineColorAttachmentDescriptor *a) {
        a.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskAlpha;
    }, MTLClearColorMake(0, 0.5, 0.5, 1), f4(1, 1, 1, 0.5f), 1, rects, ex, 1, nil);
}

static int t_mrt(void)
{
    const int W = 64, H = 64;
    MTLPixelFormat f[4] = { MTLPixelFormatRGBA8Unorm, MTLPixelFormatR32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR32Uint };
    int bpp[4] = { 4, 4, 8, 4 };
    MTLClearColor cc[4] = { { 0, 0, 1, 1 }, { 7.5, 0, 0, 0 }, { 0.5, -2, 3, 1 }, { 42, 0, 0, 0 } };
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_mrt", f[0]);
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    NSMutableArray *rts = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        pd.colorAttachments[i].pixelFormat = f[i];
        id<MTLTexture> t = mkrt(f[i], W, H);
        [rts addObject:t];
        rp.colorAttachments[i].texture = t;
        rp.colorAttachments[i].loadAction = MTLLoadActionClear;
        rp.colorAttachments[i].storeAction = MTLStoreActionStore;
        rp.colorAttachments[i].clearColor = cc[i];
    }
    id<MTLRenderPipelineState> ps = mkrps(pd, "MRT x4");
    F4 v[6], c[6];
    quadPx(v, W, H, 0, 0, 32, 64, 0.5f);
    fillc(c, 6, WHITE);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof v, 0);
        vbytes(e, cp, sizeof c, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    NSData *d0 = readtex(rts[0], 0, 0, bpp[0]), *d1 = readtex(rts[1], 0, 0, bpp[1]), *d2 = readtex(rts[2], 0, 0, bpp[2]),
           *d3 = readtex(rts[3], 0, 0, bpp[3]);
    const float *r1 = d1.bytes;
    const uint16_t *r2 = d2.bytes;
    const uint32_t *r3 = d3.bytes;
    uint16_t hin[4] = { f2h(-1.5f), f2h(2.25f), f2h(100), f2h(0.5f) }, hcl[4] = { f2h(0.5f), f2h(-2), f2h(3), f2h(1) };
    for (int y = 1; y < H - 1; y++)
        for (int x = 1; x < W - 1; x++) {
            if (x == 31 || x == 32)
                continue;
            int in = x < 32;
            expectPx(d0, W, x, y, in ? 64 : 0, in ? 128 : 0, in ? 191 : 255, 255, 1, "attachment 0 RGBA8Unorm");
            float e1 = in ? x + 0.5f : 7.5f;
            CHECK(r1[y * W + x] == e1, "attachment 1 R32Float (%d,%d) expected %g got %g", x, y, e1, r1[y * W + x]);
            CHECK(!memcmp(r2 + (y * W + x) * 4, in ? hin : hcl, 8), "attachment 2 RGBA16Float (%d,%d) got %g,%g,%g,%g", x, y,
                  h2f(r2[(y * W + x) * 4]), h2f(r2[(y * W + x) * 4 + 1]), h2f(r2[(y * W + x) * 4 + 2]),
                  h2f(r2[(y * W + x) * 4 + 3]));
            uint32_t e3 = in ? (uint32_t)(x * 1000 + y) : 42;
            CHECK(r3[y * W + x] == e3, "attachment 3 R32Uint (%d,%d) expected %u got %u", x, y, e3, r3[y * W + x]);
        }
    return okf("4 color attachments (RGBA8/R32F/RGBA16F/R32U) with per-attachment clears ok");
}

static int t_msaa_resolve(void)
{
    if (![gDev supportsTextureSampleCount:4])
        skipf("supportsTextureSampleCount:4 = NO");
    const int W = 64, H = 64;
    MTLTextureDescriptor *md = td2d(MTLPixelFormatRGBA8Unorm, W, H, NO, MTLTextureUsageRenderTarget, MTLStorageModePrivate);
    md.textureType = MTLTextureType2DMultisample;
    md.sampleCount = 4;
    id<MTLTexture> ms = newtex(md), res = mkrt(MTLPixelFormatRGBA8Unorm, W, H), res2 = mkrt(MTLPixelFormatRGBA8Unorm, W, H);
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.rasterSampleCount = 4;
    id<MTLRenderPipelineState> ps = mkrps(pd, "msaa 4x");
    MTLRenderPassDescriptor *rp = passFor(ms, kBlack);
    rp.colorAttachments[0].resolveTexture = res;
    rp.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
    F4 v[3] = { ndc(W, H, 0, 0, 0.5f), ndc(W, H, 64, 64, 0.5f), ndc(W, H, 0, 64, 0.5f) }, c[3] = { WHITE, WHITE, WHITE };
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof(F4) * 3, 0);
        vbytes(e, cp, sizeof(F4) * 3, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    });
    MTLRenderPassDescriptor *rp2 = passFor(ms, kBlack);
    rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp2.colorAttachments[0].resolveTexture = res2;
    rp2.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
    drawPass(rp2, ^(id<MTLRenderCommandEncoder> e) {
    });
    NSData *d = readtex(res, 0, 0, 4), *d2 = readtex(res2, 0, 0, 4);
    int partial = 0;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const uint8_t *p = PX(d, W, x, y);
            if (y > x + 1)
                CHECK(p[0] >= 250, "inside pixel (%d,%d) = %u (expected 255)", x, y, p[0]);
            else if (x > y + 1)
                CHECK(p[0] <= 5, "outside pixel (%d,%d) = %u (expected 0)", x, y, p[0]);
            else if (x == y && p[0] > 20 && p[0] < 235)
                partial++;
        }
    CHECK(partial >= 48, "only %d/64 diagonal pixels have partial coverage (no MSAA?) e.g. (10,10)=%u", partial,
          PX(d, W, 10, 10)[0]);
    CHECK(!memcmp(d.bytes, d2.bytes, W * H * 4), "MSAA texture stored + reloaded + resolved differs from first resolve");
    return okf("4x MSAA resolve: %d/64 edge pixels partial; StoreAndMultisampleResolve + Load re-resolve ok (e.g. %u)", partial,
               PX(d, W, 10, 10)[0]);
}

static id<MTLTexture> tex4x4(uint8_t T[64])
{
    for (int i = 0; i < 64; i++)
        T[i] = (i % 4 == 3) ? 255 : (uint8_t)rnd();
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, 4, 4, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(t, 0, 0, T, 4);
    return t;
}
static NSData *texRender(NSString *fs, id<MTLTexture> t, id<MTLSamplerState> s, int W, int H, float u0, float v0, float u1,
                         float v1)
{
    id<MTLRenderPipelineState> ps = simplePS(@"vs_uv", fs);
    F4 v[6], c[6];
    uvQuadPx(v, W, H, 0, 0, W, H, u0, v0, u1, v1);
    fillc(c, 6, WHITE);
    F4 *vp = v, *cp = c;
    return render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 6, 1);
        [e setFragmentTexture:t atIndex:0];
        if (s)
            [e setFragmentSamplerState:s atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
}

static int t_sample_nearest_linear(void)
{
    uint8_t T[64];
    id<MTLTexture> t = tex4x4(T);
    NSData *d = texRender(@"fs_tex", t,
                          mksampler(MTLSamplerMinMagFilterNearest, MTLSamplerMipFilterNotMipmapped,
                                    MTLSamplerAddressModeClampToEdge),
                          64, 64, 0, 0, 1, 1);
    for (int y = 0; y < 64; y++)
        for (int x = 0; x < 64; x++) {
            const uint8_t *e = T + ((y / 16) * 4 + x / 16) * 4;
            expectPx(d, 64, x, y, e[0], e[1], e[2], e[3], 1, "nearest 4x4 -> 64x64");
        }
    uint8_t T2[8] = { 0, 0, 0, 255, 255, 255, 255, 255 };
    id<MTLTexture> t2 = newtex(td2d(MTLPixelFormatRGBA8Unorm, 2, 1, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(t2, 0, 0, T2, 4);
    d = texRender(@"fs_tex", t2,
                  mksampler(MTLSamplerMinMagFilterLinear, MTLSamplerMipFilterNotMipmapped, MTLSamplerAddressModeClampToEdge), 64,
                  8, 0, 0, 1, 1);
    for (int x = 0; x < 64; x++) {
        float tt = fminf(fmaxf((x + 0.5f) / 64 * 2 - 0.5f, 0), 1);
        int e = (int)lrintf(tt * 255);
        expectPx(d, 64, x, 4, e, e, e, 255, 4, "linear 2x1 gradient");
    }
    return okf("fragment sampling nearest (4x4) + linear (2x1 gradient) ok");
}

static int t_sample_address_modes(void)
{
    uint8_t T[64];
    id<MTLTexture> t = tex4x4(T);
    struct {
        const char *name;
        NSString *fs;
        MTLSamplerAddressMode am;
        float u0, u1;
    } modes[] = { { "clamp_to_edge", @"fs_tex", MTLSamplerAddressModeClampToEdge, -0.5f, 1.5f },
                  { "repeat(constexpr)", @"fs_tex_rep", MTLSamplerAddressModeRepeat, 0, 2 },
                  { "clamp_to_zero", @"fs_tex", MTLSamplerAddressModeClampToZero, -0.5f, 1.5f },
                  { "mirror_repeat", @"fs_tex", MTLSamplerAddressModeMirrorRepeat, 0, 2 } };
    for (int m = 0; m < 4; m++) {
        id<MTLSamplerState> s = mksampler(MTLSamplerMinMagFilterNearest, MTLSamplerMipFilterNotMipmapped, modes[m].am);
        NSData *d = texRender(modes[m].fs, t, s, 64, 64, modes[m].u0, modes[m].u0, modes[m].u1, modes[m].u1);
        for (int y = 0; y < 64; y++)
            for (int x = 0; x < 64; x++) {
                float u = modes[m].u0 + (modes[m].u1 - modes[m].u0) * (x + 0.5f) / 64,
                      v = modes[m].u0 + (modes[m].u1 - modes[m].u0) * (y + 0.5f) / 64;
                if (fabsf(u * 4 - rintf(u * 4)) < 0.1f || fabsf(v * 4 - rintf(v * 4)) < 0.1f)
                    continue;
                int tx, ty, zero = 0;
                float uu = u, vv = v;
                if (m == 0)
                    uu = fminf(fmaxf(u, 0), 0.999f), vv = fminf(fmaxf(v, 0), 0.999f);
                if (m == 1)
                    uu = u - floorf(u), vv = v - floorf(v);
                if (m == 2)
                    zero = u < 0 || u > 1 || v < 0 || v > 1;
                if (m == 3)
                    uu = u > 1 ? 2 - u : u, vv = v > 1 ? 2 - v : v;
                tx = (int)floorf(uu * 4), ty = (int)floorf(vv * 4);
                const uint8_t *e = T + (ty * 4 + tx) * 4;
                if (zero)
                    expectPx(d, 64, x, y, 0, 0, 0, 0, 1, modes[m].name);
                else
                    expectPx(d, 64, x, y, e[0], e[1], e[2], e[3], 1, modes[m].name);
            }
    }
    return okf("clamp_to_edge / repeat / clamp_to_zero / mirror_repeat ok");
}

static const uint8_t kPal[8][4] = { { 255, 0, 0, 255 },   { 0, 255, 0, 255 },   { 0, 0, 255, 255 }, { 255, 255, 0, 255 },
                                    { 255, 0, 255, 255 }, { 0, 255, 255, 255 }, { 255, 255, 255, 255 }, { 128, 64, 32, 255 } };
static int t_sample_mip_lod(void)
{
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, 64, 64, YES, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    CHECK(t.mipmapLevelCount == 7, "mipmapLevelCount %lu", (unsigned long)t.mipmapLevelCount);
    uint8_t buf[64 * 64 * 4];
    for (int lv = 0; lv < 7; lv++) {
        for (int i = 0; i < 64 * 64; i++)
            memcpy(buf + i * 4, kPal[lv], 4);
        upload(t, 0, lv, buf, 4);
    }
    id<MTLSamplerState> s = mksampler(MTLSamplerMinMagFilterNearest, MTLSamplerMipFilterNearest, MTLSamplerAddressModeClampToEdge);
    id<MTLRenderPipelineState> pl = simplePS(@"vs_uv", @"fs_tex_lod"), pa = simplePS(@"vs_uv", @"fs_tex");
    const int W = 64, H = 64;
    F4 v[48], c[48];
    for (int lv = 0; lv < 7; lv++) {
        uvQuadPx(v + lv * 6, W, H, lv * 8, 0, lv * 8 + 8, 8, 0, 0, 1, 1);
        fillc(c + lv * 6, 6, f4((float)lv, 0, 0, 1));
    }
    F4 va[12];
    uvQuadPx(va, W, H, 0, 16, 16, 32, 0, 0, 1, 1);   // 64 texels over 16 px -> lod 2
    uvQuadPx(va + 6, W, H, 32, 16, 64, 48, 0, 0, 1, 1);  // over 32 px -> lod 1
    F4 *vp = v, *cp = c, *vap = va;
    NSData *d = render8(nil, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        [e setFragmentTexture:t atIndex:0];
        [e setFragmentSamplerState:s atIndex:0];
        [e setRenderPipelineState:pl];
        vbytes(e, vp, sizeof(F4) * 42, 0);
        vbytes(e, cp, sizeof(F4) * 42, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:42];
        [e setRenderPipelineState:pa];
        vbytes(e, vap, sizeof(F4) * 12, 0);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:12];
    });
    for (int lv = 0; lv < 7; lv++)
        expectPx(d, W, lv * 8 + 4, 4, kPal[lv][0], kPal[lv][1], kPal[lv][2], 255, 1, "explicit level(lod)");
    expectPx(d, W, 8, 24, kPal[2][0], kPal[2][1], kPal[2][2], 255, 1, "implicit lod (64 texels over 16 px -> level 2)");
    expectPx(d, W, 48, 32, kPal[1][0], kPal[1][1], kPal[1][2], 255, 1, "implicit lod (64 texels over 32 px -> level 1)");
    return okf("explicit level(0..6) and derivative-based lod selection ok");
}

static int t_sample_compare(void)
{
    const int W = 16, H = 16;
    float dv[W * H];
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            dv[y * W + x] = x / 16.0f;
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatDepth32Float, W, H, NO, MTLTextureUsageShaderRead, MTLStorageModePrivate));
    upload(t, 0, 0, dv, 4);
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.compareFunction = MTLCompareFunctionLess;
    id<MTLSamplerState> s = [gDev newSamplerStateWithDescriptor:sd];
    CHECK(s, "compare sampler nil");
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_cmp");
    F4 v[6], c[6];
    quadPx(v, W, H, 0, 0, W, H, 0);
    fillc(c, 6, f4(0.5f, 0, 0, 1));
    F4 *vp = v, *cp = c;
    NSData *d = render8(ps, W, H, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 6, 1);
        [e setFragmentTexture:t atIndex:0];
        [e setFragmentSamplerState:s atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    for (int x = 0; x < W; x++) {
        int e = x >= 9 ? 255 : 0;
        expectPx(d, W, x, 8, e, e, e, 255, 1, "sample_compare(less, ref 0.5) vs depth x/16");
    }
    return okf("depth2d sample_compare with compare sampler ok");
}

static int simple_draw(const char *what, MTLPrimitiveType pt, NSString *vs, NSString *fs, F4 *v, F4 *c, int n, DrawBlk pre,
                       NSData **out)
{
    id<MTLRenderPipelineState> ps = simplePS(vs, fs);
    *out = render8(ps, 64, 64, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        if (pre)
            pre(e);
        vbytes(e, v, sizeof(F4) * n, 0);
        vbytes(e, c, sizeof(F4) * n, 1);
        [e drawPrimitives:pt vertexStart:0 vertexCount:n];
    });
    return 0;
}

static int t_prim_points(void)
{
    F4 v[4] = { ndc(64, 64, 10, 10, 0.5f), ndc(64, 64, 50, 10, 0.5f), ndc(64, 64, 10, 50, 0.5f), ndc(64, 64, 50, 50, 0.5f) },
       c[4] = { RED, GREEN, BLUE, WHITE };
    NSData *d;
    simple_draw("points", MTLPrimitiveTypePoint, @"vs_pt", @"fs_pt", v, c, 4, nil, &d);
    int pos[4][2] = { { 10, 10 }, { 50, 10 }, { 10, 50 }, { 50, 50 } };
    for (int i = 0; i < 4; i++) {
        expectPx(d, 64, pos[i][0], pos[i][1], (int)(c[i].x * 255), (int)(c[i].y * 255), (int)(c[i].z * 255), 255, 1, "point centre");
        expectPx(d, 64, pos[i][0] - 1, pos[i][1] - 1, (int)(c[i].x * 255), (int)(c[i].y * 255), (int)(c[i].z * 255), 255, 1,
                 "point size 4 coverage");
        expectPx(d, 64, pos[i][0] + 4, pos[i][1] + 4, 0, 0, 0, 255, 0, "outside point");
    }
    expectPx(d, 64, 30, 30, 0, 0, 0, 255, 0, "background");
    return okf("4 points with [[point_size]]=4 ok");
}

static int t_prim_lines(void)
{
    F4 v[2] = { ndc(64, 64, 0, 20.5f, 0.5f), ndc(64, 64, 64, 20.5f, 0.5f) }, c[2] = { RED, RED },
       vs[3] = { ndc(64, 64, 40.5f, 2, 0.5f), ndc(64, 64, 40.5f, 50.5f, 0.5f), ndc(64, 64, 62, 50.5f, 0.5f) },
       cs[3] = { GREEN, GREEN, GREEN };
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    F4 *vp = v, *cp = c, *vsp = vs, *csp = cs;
    NSData *d = render8(ps, 64, 64, kBlack, ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, sizeof(F4) * 2, 0);
        vbytes(e, cp, sizeof(F4) * 2, 1);
        [e drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:2];
        vbytes(e, vsp, sizeof(F4) * 3, 0);
        vbytes(e, csp, sizeof(F4) * 3, 1);
        [e drawPrimitives:MTLPrimitiveTypeLineStrip vertexStart:0 vertexCount:3];
    });
    for (int x = 2; x < 62; x++)
        if (x < 39 || x > 42)
            expectPx(d, 64, x, 20, 255, 0, 0, 255, 1, "line list (row 20)");
    for (int x = 0; x < 64; x += 7)
        expectPx(d, 64, x, 23, 0, 0, 0, 255, 0, "below line");
    for (int y = 4; y < 48; y++)
        if (y < 19 || y > 22)
            expectPx(d, 64, 40, y, 0, 255, 0, 255, 1, "line strip segment 1 (column 40)");
    for (int x = 44; x < 60; x++)
        expectPx(d, 64, x, 50, 0, 255, 0, 255, 1, "line strip segment 2 (row 50)");
    return okf("line list + line strip ok");
}

static int t_prim_tri_strip(void)
{
    F4 v[4], c[4];
    quad4Px(v, 64, 64, 16, 16, 48, 48, 0.5f);
    fillc(c, 4, BLUE);
    NSData *d;
    simple_draw("strip", MTLPrimitiveTypeTriangleStrip, @"vs_basic", @"fs_col", v, c, 4, nil, &d);
    expectRect(d, 64, 16, 16, 48, 48, 0, 0, 255, 255, 1, "triangle strip quad");
    expectRect(d, 64, 0, 0, 64, 16, 0, 0, 0, 255, 0, "outside");
    return okf("4-vertex triangle strip ok");
}

static int t_scissor_viewport(void)
{
    F4 v[6], c[6];
    quadPx(v, 64, 64, 0, 0, 64, 64, 0.5f);
    fillc(c, 6, RED);
    NSData *d;
    simple_draw("scissor", MTLPrimitiveTypeTriangle, @"vs_basic", @"fs_col", v, c, 6, ^(id<MTLRenderCommandEncoder> e) {
        [e setScissorRect:(MTLScissorRect){ 16, 8, 24, 40 }];
    }, &d);
    expectRect(d, 64, 16, 8, 40, 48, 255, 0, 0, 255, 1, "inside scissor");
    expectRect(d, 64, 0, 0, 16, 64, 0, 0, 0, 255, 0, "left of scissor");
    expectRect(d, 64, 40, 0, 64, 64, 0, 0, 0, 255, 0, "right of scissor");
    expectRect(d, 64, 0, 48, 64, 64, 0, 0, 0, 255, 0, "below scissor");
    simple_draw("viewport", MTLPrimitiveTypeTriangle, @"vs_basic", @"fs_col", v, c, 6, ^(id<MTLRenderCommandEncoder> e) {
        [e setViewport:(MTLViewport){ 32, 0, 32, 32, 0, 1 }];
    }, &d);
    expectRect(d, 64, 32, 0, 64, 32, 255, 0, 0, 255, 1, "inside viewport");
    expectRect(d, 64, 0, 0, 32, 64, 0, 0, 0, 255, 0, "left of viewport");
    expectRect(d, 64, 32, 32, 64, 64, 0, 0, 0, 255, 0, "below viewport");
    return okf("scissor rect + viewport ok");
}

static int t_cull_winding(void)
{
    // A: TL,TR,BL (clockwise on screen); B: TL,BL,TR (counter-clockwise)
    F4 v[6] = { ndc(64, 64, 4, 4, 0.5f),  ndc(64, 64, 28, 4, 0.5f), ndc(64, 64, 4, 60, 0.5f),
                ndc(64, 64, 36, 4, 0.5f), ndc(64, 64, 36, 60, 0.5f), ndc(64, 64, 60, 4, 0.5f) },
       c[6];
    fillc(c, 6, WHITE);
    NSData *d;
    simple_draw("front_facing", MTLPrimitiveTypeTriangle, @"vs_basic", @"fs_face", v, c, 6, nil, &d);
    expectPx(d, 64, 8, 10, 0, 255, 0, 255, 1, "CW triangle with default winding (CW front) -> front_facing");
    expectPx(d, 64, 40, 10, 255, 0, 0, 255, 1, "CCW triangle -> back facing");
    simple_draw("cull", MTLPrimitiveTypeTriangle, @"vs_basic", @"fs_col", v, c, 6, ^(id<MTLRenderCommandEncoder> e) {
        [e setFrontFacingWinding:MTLWindingCounterClockwise];
        [e setCullMode:MTLCullModeBack];
    }, &d);
    expectPx(d, 64, 8, 10, 0, 0, 0, 255, 0, "CW triangle culled (front=CCW, cull back)");
    expectPx(d, 64, 40, 10, 255, 255, 255, 255, 1, "CCW triangle kept");
    return okf("[[front_facing]], setFrontFacingWinding + setCullMode ok");
}

static int t_fill_mode_lines(void)
{
    F4 v[3] = { ndc(64, 64, 8.5f, 8.5f, 0.5f), ndc(64, 64, 56.5f, 8.5f, 0.5f), ndc(64, 64, 8.5f, 56.5f, 0.5f) }, c[3];
    fillc(c, 3, WHITE);
    NSData *d;
    simple_draw("wire", MTLPrimitiveTypeTriangle, @"vs_basic", @"fs_col", v, c, 3, ^(id<MTLRenderCommandEncoder> e) {
        [e setTriangleFillMode:MTLTriangleFillModeLines];
    }, &d);
    int lit = 0;
    for (int i = 0; i < 64 * 64; i++)
        lit += ((const uint8_t *)d.bytes)[i * 4] > 128;
    expectPx(d, 64, 20, 20, 0, 0, 0, 255, 0, "interior must be empty in line fill mode");
    expectPx(d, 64, 30, 8, 255, 255, 255, 255, 1, "top edge");
    CHECK(lit > 100 && lit < 400, "%d lit pixels (expected ~165 for the outline)", lit);
    return okf("setTriangleFillMode:Lines: %d outline pixels", lit);
}

static int t_load_action_load(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H), dt = mkrt(MTLPixelFormatDepth32Float, W, H);
    MTLRenderPassDescriptor *rp = passFor(rt, MTLClearColorMake(1, 0, 0, 1));
    rp.depthAttachment.texture = dt;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
    });
    MTLRenderPassDescriptor *rp2 = passFor(rt, MTLClearColorMake(0, 0, 1, 1));
    rp2.colorAttachments[0].loadAction = MTLLoadActionLoad;
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    F4 v[6], c[6];
    quadPx(v, W, H, 16, 16, 48, 48, 0.5f);
    fillc(c, 6, GREEN);
    F4 *vp = v, *cp = c;
    drawPass(rp2, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof v, 0);
        vbytes(e, cp, sizeof c, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    NSData *d = readtex(rt, 0, 0, 4);
    expectRect(d, W, 0, 0, 64, 16, 255, 0, 0, 255, 1, "preserved clear from pass 1 (loadAction Load)");
    expectRect(d, W, 16, 16, 48, 48, 0, 255, 0, 255, 1, "pass 2 draw");
    return okf("clear-only pass (+depth DontCare) then loadAction Load pass ok");
}

static int t_frag_side_effects_discard(void)
{
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_side");
    id<MTLBuffer> cnt = sbuf(4), mark = sbuf(64 * 64 * 4);
    F4 v[6], c[6];
    quadPx(v, 64, 64, 0, 0, 64, 64, 0.5f);
    fillc(c, 6, WHITE);
    F4 *vp = v, *cp = c;
    NSData *d = render8(ps, 64, 64, MTLClearColorMake(1, 0, 0, 1), ^(id<MTLRenderCommandEncoder> e) {
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 6, 1);
        [e setFragmentBuffer:cnt offset:0 atIndex:0];
        [e setFragmentBuffer:mark offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    expectRect(d, 64, 0, 0, 32, 64, 255, 0, 0, 255, 1, "discarded half keeps clear color");
    expectRect(d, 64, 32, 0, 64, 64, 0, 255, 0, 255, 1, "kept half");
    uint32_t n = *(uint32_t *)cnt.contents;
    const uint32_t *m = mark.contents;
    CHECK(n == 2048, "fragment atomic counter %u (expected 2048)", n);
    for (int i = 0; i < 4096; i++)
        CHECK(m[i] == (uint32_t)((i % 64) >= 32), "fragment buffer write at pixel %d = %u", i, m[i]);
    return okf("discard_fragment + fragment device-buffer writes/atomics ok");
}

static int t_depth_only_pass(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> dt = mkrt(MTLPixelFormatDepth32Float, W, H);
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = dt;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = mkfn(rlib(), @"vs_basic");
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> ps = mkrps(pd, "depth-only (no fragment fn)");
    id<MTLDepthStencilState> ds = dss(MTLCompareFunctionLess, YES);
    F4 v[6], c[6];
    quadPx(v, W, H, 0, 0, 32, 64, 0.3f);
    fillc(c, 6, WHITE);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        [e setDepthStencilState:ds];
        vbytes(e, vp, sizeof v, 0);
        vbytes(e, cp, sizeof c, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    NSData *dd = readtex(dt, 0, 0, 4);
    const float *z = dd.bytes;
    for (int y = 1; y < H - 1; y++)
        for (int x = 1; x < W - 1; x++)
            if (x < 31 || x > 32)
                CHECK(fabsf(z[y * W + x] - (x < 32 ? 0.3f : 1.0f)) < 1e-5f, "depth (%d,%d) expected %g got %g", x, y,
                      x < 32 ? 0.3 : 1.0, z[y * W + x]);
    return okf("depth-only pass (no color attachment, no fragment function) ok");
}

static int t_render_no_attachments(void)
{
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.renderTargetWidth = 64;
    rp.renderTargetHeight = 64;
    rp.defaultRasterSampleCount = 1;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = mkfn(rlib(), @"vs_basic");
    pd.fragmentFunction = mkfn(rlib(), @"fs_mark");
    id<MTLRenderPipelineState> ps = mkrps(pd, "no attachments");
    id<MTLBuffer> cnt = sbuf(4), mark = sbuf(64 * 64 * 4);
    F4 v[6], c[6];
    quadPx(v, 64, 64, 0, 0, 64, 64, 0.5f);
    fillc(c, 6, WHITE);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 6, 1);
        [e setFragmentBuffer:cnt offset:0 atIndex:0];
        [e setFragmentBuffer:mark offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    uint32_t n = *(uint32_t *)cnt.contents;
    const uint32_t *m = mark.contents;
    CHECK(n == 4096, "fragment count %u (expected 4096)", n);
    for (int i = 0; i < 4096; i++)
        CHECK(m[i] == 1u + (uint32_t)(i % 64), "pixel %d mark %u", i, m[i]);
    return okf("attachment-less render pass (renderTargetWidth/Height) with fragment buffer writes ok");
}

static int t_rtt_chain(void)
{
    const int W = 64, H = 64;
    id<MTLTexture> A = mkrt(MTLPixelFormatRGBA8Unorm, W, H), Bt = mkrt(MTLPixelFormatRGBA8Unorm, W, H);
    id<MTLRenderPipelineState> pg = simplePS(@"vs_basic", @"fs_col"), pi = simplePS(@"vs_basic", @"fs_inv");
    F4 v[6], c[6] = { RED, GREEN, BLUE, GREEN, WHITE, BLUE };
    quadPx(v, W, H, 0, 0, W, H, 0.5f);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:passFor(A, kBlack)];
    [e setRenderPipelineState:pg];
    vbytes(e, v, sizeof v, 0);
    vbytes(e, c, sizeof c, 1);
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    [e endEncoding];
    e = [cb renderCommandEncoderWithDescriptor:passFor(Bt, kBlack)];
    [e setRenderPipelineState:pi];
    vbytes(e, v, sizeof v, 0);
    vbytes(e, c, sizeof c, 1);
    [e setFragmentTexture:A atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    [e endEncoding];
    waitcb(cb, "two-pass chain");
    NSData *da = readtex(A, 0, 0, 4), *db = readtex(Bt, 0, 0, 4);
    int distinct = 0;
    for (int i = 0; i < W * H; i++) {
        const uint8_t *a = (const uint8_t *)da.bytes + i * 4, *b = (const uint8_t *)db.bytes + i * 4;
        distinct += a[0] != ((const uint8_t *)da.bytes)[0];
        for (int ch = 0; ch < 3; ch++)
            CHECK(abs(b[ch] - (255 - a[ch])) <= 1, "pixel %d ch %d: pass1 %u pass2 %u (expected inverse)", i, ch, a[ch], b[ch]);
    }
    CHECK(distinct > 100, "pass 1 output looks flat (%d distinct)", distinct);
    return okf("render-to-texture then read it in a second pass (same command buffer) ok");
}

static int t_render_array_slice(void)
{
    MTLTextureDescriptor *d = td2d(MTLPixelFormatRGBA8Unorm, 32, 32, NO, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                   MTLStorageModePrivate);
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = 4;
    id<MTLTexture> t = newtex(d);
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    F4 v[6], c[6];
    quadPx(v, 32, 32, 8, 8, 24, 24, 0.5f);
    fillc(c, 6, WHITE);
    for (int s = 0; s < 4; s++) {
        MTLRenderPassDescriptor *rp =
            passFor(t, MTLClearColorMake(kPal[s][0] / 255.0, kPal[s][1] / 255.0, kPal[s][2] / 255.0, 1));
        rp.colorAttachments[0].slice = s;
        F4 *vp = v, *cp = c;
        drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
            if (s == 2) {
                [e setRenderPipelineState:ps];
                vbytes(e, vp, sizeof(F4) * 6, 0);
                vbytes(e, cp, sizeof(F4) * 6, 1);
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
        });
    }
    for (int s = 0; s < 4; s++) {
        NSData *r = readtex(t, s, 0, 4);
        expectPx(r, 32, 2, 2, kPal[s][0], kPal[s][1], kPal[s][2], 255, 1, "slice clear");
        if (s == 2)
            expectRect(r, 32, 8, 8, 24, 24, 255, 255, 255, 255, 1, "slice 2 draw");
        else
            expectPx(r, 32, 16, 16, kPal[s][0], kPal[s][1], kPal[s][2], 255, 1, "other slice untouched");
    }
    return okf("render into texture2d_array slices (colorAttachments.slice) ok");
}

static int t_render_layered(void)
{
    MTLTextureDescriptor *d = td2d(MTLPixelFormatRGBA8Unorm, 32, 32, NO, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                   MTLStorageModePrivate);
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = 4;
    id<MTLTexture> t = newtex(d);
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_layer", @"fs_layer", MTLPixelFormatRGBA8Unorm);
    pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    id<MTLRenderPipelineState> ps = mkrps(pd, "layered");
    MTLRenderPassDescriptor *rp = passFor(t, kBlack);
    rp.renderTargetArrayLength = 4;
    F4 v[6], c[4];
    quadPx(v, 32, 32, 0, 0, 32, 32, 0.5f);
    for (int s = 0; s < 4; s++)
        c[s] = f4(kPal[s][0] / 255.0f, kPal[s][1] / 255.0f, kPal[s][2] / 255.0f, 1);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 4, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6 instanceCount:4];
    });
    for (int s = 0; s < 4; s++) {
        NSData *r = readtex(t, s, 0, 4);
        expectRect(r, 32, 0, 0, 32, 32, kPal[s][0], kPal[s][1], kPal[s][2], 255, 1, "layer via [[render_target_array_index]]");
    }
    return okf("layered rendering (render_target_array_index = instance) into 4 slices ok");
}

static int t_render_cube_face(void)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:16
                                                                               mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = newtex(d);
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    F4 v[6], c[6];
    quadPx(v, 16, 16, 0, 0, 6, 6, 0.5f);
    fillc(c, 6, WHITE);
    for (int f = 0; f < 6; f++) {
        MTLRenderPassDescriptor *rp =
            passFor(t, MTLClearColorMake(kPal[f][0] / 255.0, kPal[f][1] / 255.0, kPal[f][2] / 255.0, 1));
        rp.colorAttachments[0].slice = f;
        F4 *vp = v, *cp = c;
        drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
            if (f == 3) {
                [e setRenderPipelineState:ps];
                vbytes(e, vp, sizeof(F4) * 6, 0);
                vbytes(e, cp, sizeof(F4) * 6, 1);
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            }
        });
    }
    for (int f = 0; f < 6; f++) {
        NSData *r = readtex(t, f, 0, 4);
        expectPx(r, 16, 12, 12, kPal[f][0], kPal[f][1], kPal[f][2], 255, 1, "cube face clear");
        if (f == 3)
            expectPx(r, 16, 2, 2, 255, 255, 255, 255, 1, "face 3 draw");
    }
    id<MTLLibrary> l = mklib(MSL(
        kernel void k(texturecube<float> t [[texture(0)]], device float4 *o [[buffer(0)]]) {
            constexpr sampler s(filter::nearest);
            o[0] = t.sample(s, float3(1, 0, 0), level(0.0f));
            o[1] = t.sample(s, float3(-1, 0, 0), level(0.0f));
            o[2] = t.sample(s, float3(0, 1, 0), level(0.0f));
            o[3] = t.sample(s, float3(0, -1, 0), level(0.0f));
            o[4] = t.sample(s, float3(0, 0, 1), level(0.0f));
            o[5] = t.sample(s, float3(0, 0, -1), level(0.0f));
        }));
    id<MTLBuffer> O = sbufv(96, 0xee);
    run1d(mkcps(l, @"k"), @[ O, t ], 1, 1);
    const float *o = O.contents;
    for (int f = 0; f < 6; f++)
        CHECK(fabsf(o[f * 4] - kPal[f][0] / 255.0f) < 2e-3f && fabsf(o[f * 4 + 1] - kPal[f][1] / 255.0f) < 2e-3f &&
                  fabsf(o[f * 4 + 2] - kPal[f][2] / 255.0f) < 2e-3f,
              "sampling rendered cube face %d got %g,%g,%g", f, o[f * 4], o[f * 4 + 1], o[f * 4 + 2]);
    return okf("render to 6 cube faces + sample them as texturecube ok");
}

static int t_render_mip_level(void)
{
    id<MTLTexture> t = newtex(td2d(MTLPixelFormatRGBA8Unorm, 64, 64, YES, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead,
                                   MTLStorageModePrivate));
    id<MTLRenderPipelineState> ps = simplePS(@"vs_basic", @"fs_col");
    drawPass(passFor(t, MTLClearColorMake(1, 0, 0, 1)), ^(id<MTLRenderCommandEncoder> e) {
    });
    MTLRenderPassDescriptor *rp = passFor(t, MTLClearColorMake(0, 0, 1, 1));
    rp.colorAttachments[0].level = 1;
    F4 v[6], c[6];
    quadPx(v, 32, 32, 8, 8, 24, 24, 0.5f);
    fillc(c, 6, GREEN);
    F4 *vp = v, *cp = c;
    drawPass(rp, ^(id<MTLRenderCommandEncoder> e) {
        [e setRenderPipelineState:ps];
        vbytes(e, vp, sizeof(F4) * 6, 0);
        vbytes(e, cp, sizeof(F4) * 6, 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    });
    NSData *l0 = readtex(t, 0, 0, 4), *l1 = readtex(t, 0, 1, 4);
    expectRect(l0, 64, 0, 0, 64, 64, 255, 0, 0, 255, 1, "level 0 untouched");
    expectRect(l1, 32, 8, 8, 24, 24, 0, 255, 0, 255, 1, "level 1 draw");
    expectRect(l1, 32, 0, 0, 32, 8, 0, 0, 255, 255, 1, "level 1 clear");
    return okf("render into mip level 1 (32x32) ok");
}

static int t_perf_10k_tris(void)
{
    const int W = 1024, H = 1024, N = 10000;
    id<MTLBuffer> V = sbuf(N * 3 * 16), C = sbuf(N * 3 * 16);
    F4 *v = V.contents, *c = C.contents;
    for (int i = 0; i < N; i++) {
        float cx = (i % 100) * 10.24f, cy = (i / 100) * 10.24f;
        v[i * 3] = ndc(W, H, cx + 1, cy + 1, 0.5f);
        v[i * 3 + 1] = ndc(W, H, cx + 9, cy + 1, 0.5f);
        v[i * 3 + 2] = ndc(W, H, cx + 1, cy + 9, 0.5f);
        F4 col = f4((i & 255) / 255.0f, (i >> 8) / 255.0f, 1, 1);
        c[i * 3] = c[i * 3 + 1] = c[i * 3 + 2] = col;
    }
    id<MTLTexture> rt = mkrt(MTLPixelFormatRGBA8Unorm, W, H), dt = mkrt(MTLPixelFormatDepth32Float, W, H);
    MTLRenderPipelineDescriptor *pd = rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm);
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> ps = mkrps(pd, "perf");
    id<MTLDepthStencilState> ds = dss(MTLCompareFunctionLess, YES);
    double best = 1e9, sum = 0;
    for (int it = 0; it < 3; it++) {
        MTLRenderPassDescriptor *rp = passFor(rt, kBlack);
        rp.depthAttachment.texture = dt;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        id<MTLCommandBuffer> cb = [gQ commandBuffer];
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        [e setRenderPipelineState:ps];
        [e setDepthStencilState:ds];
        [e setVertexBuffer:V offset:0 atIndex:0];
        [e setVertexBuffer:C offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:N * 3];
        [e endEncoding];
        double t0 = now();
        waitcb(cb, "10k triangles");
        double ms = (now() - t0) * 1000;
        best = fmin(best, ms);
        sum += ms;
    }
    NSData *d = readtex(rt, 0, 0, 4);
    for (int i = 0; i < N; i++) {
        int x = (int)((i % 100) * 10.24f) + 3, y = (int)((i / 100) * 10.24f) + 3;
        expectPx(d, W, x, y, i & 255, i >> 8, 255, 255, 0, "triangle colour");
    }
    return okf("1024x1024, 10000 triangles: best %.2f ms, avg %.2f ms (3 runs), all 10000 verified", best, sum / 3);
}

// ------------------------------------------------------------------ misc: device, heaps, compiler
static int t_device_info(void)
{
    id<MTLDevice> d = gDev;
    printf("INFO name=%s class=%s registryID=%#llx location=%lu lowPower=%d headless=%d removable=%d\n", d.name.UTF8String,
           NSStringFromClass([d class]).UTF8String, d.registryID, (unsigned long)d.location, d.isLowPower, d.isHeadless,
           d.isRemovable);
    MTLSize m = d.maxThreadsPerThreadgroup;
    printf("INFO maxThreadsPerThreadgroup=%lux%lux%lu maxThreadgroupMemoryLength=%lu\n", (unsigned long)m.width,
           (unsigned long)m.height, (unsigned long)m.depth, (unsigned long)d.maxThreadgroupMemoryLength);
    printf("INFO recommendedMaxWorkingSetSize=%llu MB maxBufferLength=%lu MB currentAllocatedSize=%lu KB hasUnifiedMemory=%d\n",
           d.recommendedMaxWorkingSetSize >> 20, (unsigned long)(d.maxBufferLength >> 20),
           (unsigned long)(d.currentAllocatedSize >> 10), d.hasUnifiedMemory);
    struct {
        const char *n;
        MTLGPUFamily f;
    } fam[] = { { "Mac2", MTLGPUFamilyMac2 },       { "Common1", MTLGPUFamilyCommon1 }, { "Common2", MTLGPUFamilyCommon2 },
                { "Common3", MTLGPUFamilyCommon3 }, { "Metal3", MTLGPUFamilyMetal3 },   { "Apple1", MTLGPUFamilyApple1 },
                { "Apple2", MTLGPUFamilyApple2 },   { "Apple3", MTLGPUFamilyApple3 },   { "Apple4", MTLGPUFamilyApple4 },
                { "Apple5", MTLGPUFamilyApple5 },   { "Apple6", MTLGPUFamilyApple6 },   { "Apple7", MTLGPUFamilyApple7 },
                { "Apple8", MTLGPUFamilyApple8 },   { "Apple9", MTLGPUFamilyApple9 } };
    char b[512] = "";
    for (size_t i = 0; i < sizeof fam / sizeof fam[0]; i++)
        sprintf(b + strlen(b), " %s=%d", fam[i].n, [d supportsFamily:fam[i].f]);
    printf("INFO supportsFamily:%s\n", b);
    printf("INFO argumentBuffersSupport=Tier%lu readWriteTextureSupport=Tier%lu maxArgumentBufferSamplerCount=%lu\n",
           (unsigned long)d.argumentBuffersSupport + 1, (unsigned long)d.readWriteTextureSupport,
           (unsigned long)d.maxArgumentBufferSamplerCount);
    printf("INFO supports32BitFloatFiltering=%d supports32BitMSAA=%d supportsBCTextureCompression=%d "
           "depth24Stencil8=%d supportsQueryTextureLOD=%d\n",
           d.supports32BitFloatFiltering, d.supports32BitMSAA, d.supportsBCTextureCompression,
           d.depth24Stencil8PixelFormatSupported, d.supportsQueryTextureLOD);
    printf("INFO supportsDynamicLibraries=%d supportsRaytracing=%d supportsFunctionPointers=%d "
           "supportsShaderBarycentricCoordinates=%d supportsPullModelInterpolation=%d\n",
           d.supportsDynamicLibraries, d.supportsRaytracing, d.supportsFunctionPointers,
           d.supportsShaderBarycentricCoordinates, d.supportsPullModelInterpolation);
    printf("INFO sampleCounts: 1=%d 2=%d 4=%d 8=%d\n", [d supportsTextureSampleCount:1], [d supportsTextureSampleCount:2],
           [d supportsTextureSampleCount:4], [d supportsTextureSampleCount:8]);
    return okf("device properties printed as INFO lines");
}

static id<MTLLibrary> heapLib(void)
{
    return mklib(MSL(
        kernel void fill(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] = i * 3u + 1u; }
        kernel void copy5(device const uint *a [[buffer(0)]], device uint *b [[buffer(1)]], uint i [[thread_position_in_grid]]) {
            b[i] = a[i] + 5u;
        }
        kernel void tw(texture2d<float, access::write> t [[texture(0)]], uint2 g [[thread_position_in_grid]]) {
            t.write(float4(float(g.x) / 255.0f, float(g.y) / 255.0f, 7.0f / 255.0f, 1.0f), g);
        }));
}
static void checkHeapResults(id<MTLBuffer> S, NSUInteger n, NSData *td)
{
    const uint32_t *s = S.contents;
    for (NSUInteger i = 0; i < n; i++)
        CHECK(s[i] == i * 3 + 1 + 5, "heap buffer element %lu expected %lu got %u", (unsigned long)i, (unsigned long)(i * 3 + 6),
              s[i]);
    for (int y = 0; y < 64; y++)
        for (int x = 0; x < 64; x++)
            expectPx(td, 64, x, y, x, y, 7, 255, 0, "heap texture");
}

static int t_heap_automatic(void)
{
    const NSUInteger n = 16384;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 16 << 20;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> h = [gDev newHeapWithDescriptor:hd];
    CHECK(h, "newHeapWithDescriptor (automatic, private, 16 MB) returned nil");
    id<MTLBuffer> b1 = [h newBufferWithLength:n * 4 options:h.resourceOptions], b2 = [h newBufferWithLength:n * 4
                                                                                                   options:h.resourceOptions];
    MTLTextureDescriptor *td = td2d(MTLPixelFormatRGBA8Unorm, 64, 64, NO, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead,
                                    MTLStorageModePrivate);
    id<MTLTexture> tex = [h newTextureWithDescriptor:td];
    CHECK(b1 && b2 && tex, "heap allocation failed (b1=%p b2=%p tex=%p)", (__bridge void *)b1, (__bridge void *)b2,
          (__bridge void *)tex);
    id<MTLLibrary> l = heapLib();
    id<MTLBuffer> S = sbufv(n * 4, 0xee);
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e useHeap:h];
    [e setComputePipelineState:mkcps(l, @"fill")];
    [e setBuffer:b1 offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e setComputePipelineState:mkcps(l, @"copy5")];
    [e setBuffer:b1 offset:0 atIndex:0];
    [e setBuffer:b2 offset:0 atIndex:1];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e setComputePipelineState:mkcps(l, @"tw")];
    [e setTexture:tex atIndex:0];
    [e dispatchThreads:MTLSizeMake(64, 64, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:b2 sourceOffset:0 toBuffer:S destinationOffset:0 size:n * 4];
    [be endEncoding];
    waitcb(cb, "heap work");
    checkHeapResults(S, n, readtex(tex, 0, 0, 4));
    NSUInteger used = h.usedSize;
    [b1 makeAliasable];
    id<MTLBuffer> b3 = [h newBufferWithLength:n * 4 options:h.resourceOptions];
    CHECK(b3, "allocation after makeAliasable failed");
    return okf("automatic heap: 2 buffers + texture, useHeap ok (usedSize %lu KB, b1 aliasable=%d)", (unsigned long)(used >> 10),
               b1.isAliasable);
}

static int t_heap_placement(void)
{
    const NSUInteger n = 16384;
    MTLTextureDescriptor *td = td2d(MTLPixelFormatRGBA8Unorm, 64, 64, NO, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead,
                                    MTLStorageModePrivate);
    MTLResourceOptions ro = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
    td.resourceOptions = ro;
    MTLSizeAndAlign sa = [gDev heapBufferSizeAndAlignWithLength:n * 4 options:ro],
                    ta = [gDev heapTextureSizeAndAlignWithDescriptor:td];
    NSUInteger o2 = (sa.size + sa.align - 1) / sa.align * sa.align, o3 = (o2 + sa.size + ta.align - 1) / ta.align * ta.align;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    hd.size = o3 + ta.size;
    id<MTLHeap> h = [gDev newHeapWithDescriptor:hd];
    CHECK(h, "newHeapWithDescriptor (placement, %lu B) returned nil", (unsigned long)hd.size);
    id<MTLBuffer> b1 = [h newBufferWithLength:n * 4 options:ro offset:0], b2 = [h newBufferWithLength:n * 4 options:ro offset:o2],
                  b3 = [h newBufferWithLength:n * 4 options:ro offset:0];
    id<MTLTexture> tex = [h newTextureWithDescriptor:td offset:o3];
    CHECK(b1 && b2 && b3 && tex, "placement allocation failed (offsets 0/%lu/%lu)", (unsigned long)o2, (unsigned long)o3);
    id<MTLLibrary> l = heapLib();
    id<MTLBuffer> S = sbufv(n * 4, 0xee), TB = sbufv(64 * 64 * 4, 0xee);
    id<MTLFence> f1 = [gDev newFence], f2 = [gDev newFence];
    id<MTLCommandBuffer> cb = [gQ commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e useHeap:h];
    [e setComputePipelineState:mkcps(l, @"fill")];
    [e setBuffer:b1 offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e setComputePipelineState:mkcps(l, @"tw")];
    [e setTexture:tex atIndex:0];
    [e dispatchThreads:MTLSizeMake(64, 64, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e updateFence:f1];
    [e endEncoding];
    e = [cb computeCommandEncoder];
    [e waitForFence:f1];
    [e useHeap:h];
    [e setComputePipelineState:mkcps(l, @"copy5")];
    [e setBuffer:b3 offset:0 atIndex:0];  // aliases b1
    [e setBuffer:b2 offset:0 atIndex:1];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [e updateFence:f2];
    [e endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be waitForFence:f2];
    [be copyFromBuffer:b2 sourceOffset:0 toBuffer:S destinationOffset:0 size:n * 4];
    [be copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1)
               toBuffer:TB destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256 * 64];
    [be endEncoding];
    waitcb(cb, "placement heap work");
    checkHeapResults(S, n, [NSData dataWithBytes:TB.contents length:TB.length]);
    return okf("placement heap: buffers at 0/%lu (+alias at 0) and texture at %lu, fences, alias read ok", (unsigned long)o2,
               (unsigned long)o3);
}

static int t_heap_shared(void)
{
    if (!gDev.hasUnifiedMemory)
        skipf("hasUnifiedMemory=NO: Metal disallows shared-storage heaps (validation assert)");
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 4 << 20;
    hd.storageMode = MTLStorageModeShared;
    id<MTLHeap> h = [gDev newHeapWithDescriptor:hd];
    if (!h)
        skipf("shared-storage heap not supported (newHeapWithDescriptor returned nil)");
    const NSUInteger n = 16384;
    id<MTLBuffer> b = [h newBufferWithLength:n * 4 options:h.resourceOptions];
    CHECK(b, "buffer from shared heap nil");
    uint32_t *p = b.contents;
    for (NSUInteger i = 0; i < n; i++)
        p[i] = (uint32_t)i;
    id<MTLComputePipelineState> ps = mkcps(
        mklib(MSL(kernel void k(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] = b[i] * 2u + 1u; })),
        @"k");
    run1d(ps, @[ b ], n, 64);
    for (NSUInteger i = 0; i < n; i++)
        CHECK(p[i] == i * 2 + 1, "element %lu got %u", (unsigned long)i, p[i]);
    return okf("shared heap buffer CPU->GPU->CPU ok");
}

static int compile_ver(MTLLanguageVersion v, const char *name, BOOL needMetal3)
{
    if (gated() && needMetal3 && ![gDev supportsFamily:MTLGPUFamilyMetal3])
        skipf("MSL %s requires a Metal3-family device (supportsFamily:Metal3 = NO)", name);
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.languageVersion = v;
    id<MTLLibrary> l = mklibo(MSL(kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {
                                  o[i] = i * 3u + 1u;
                              }),
                              co);
    id<MTLBuffer> O = sbufv(4096, 0xee);
    run1d(mkcps(l, @"k"), @[ O ], 1024, 64);
    for (uint32_t i = 0; i < 1024; i++)
        CHECK(((uint32_t *)O.contents)[i] == i * 3 + 1, "element %u got %u", i, ((uint32_t *)O.contents)[i]);
    return okf("languageVersion %s compile + run ok", name);
}
static int t_compile_msl_2_4(void) { return compile_ver(MTLLanguageVersion2_4, "2.4", NO); }
static int t_compile_msl_3_0(void) { return compile_ver(MTLLanguageVersion3_0, "3.0", YES); }
static int t_compile_msl_3_1(void) { return compile_ver(MTLLanguageVersion3_1, "3.1", YES); }
static int t_compile_msl_3_2(void) { return compile_ver(MTLLanguageVersion3_2, "3.2", YES); }

static int t_compile_fastmath_off(void)
{
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.fastMathEnabled = NO;
    id<MTLLibrary> l = mklibo(MSL(kernel void k(device const float *x [[buffer(0)]], device uint *o [[buffer(1)]],
                                                uint i [[thread_position_in_grid]]) {
                                  float v = x[i];
                                  o[i] = isnan(v) ? 1u : isinf(v) ? 2u : (v != v ? 3u : 0u);
                              }),
                              co);
    float x[8] = { 1, NAN, INFINITY, -INFINITY, 0, -0.0f, 1e-40f, -NAN };
    uint32_t e[8] = { 0, 1, 2, 2, 0, 0, 0, 1 };
    id<MTLBuffer> X = sbufd(x, sizeof x), O = sbufv(32, 0xee);
    run1d(mkcps(l, @"k"), @[ X, O ], 8, 8);
    for (int i = 0; i < 8; i++)
        CHECK(((uint32_t *)O.contents)[i] == e[i], "isnan/isinf of %g expected %u got %u", x[i], e[i], ((uint32_t *)O.contents)[i]);
    return okf("fastMathEnabled=NO: NaN/Inf classification correct");
}

static int t_compile_error(void)
{
    NSError *e = nil;
    stage("library-compile-enter");
    id<MTLLibrary> l = [gDev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                                   "kernel void k(device float *o [[buffer(0)]]) { o[0] = undefined_symbol; }\n"
                                          options:nil
                                            error:&e];
    stage("library-compile-return");
    CHECK(!l, "invalid source compiled successfully?!");
    CHECK(e, "nil library but no NSError");
    id<MTLLibrary> good = mklib(MSL(kernel void k(device float *o [[buffer(0)]]) { o[0] = 1.0f; }));
    CHECK(![good newFunctionWithName:@"does_not_exist"], "newFunctionWithName for missing name returned non-nil");
    NSString *msg = errstr(e);
    return okf("NSError returned: %.300s", msg.UTF8String);
}

static int t_compile_async(void)
{
    __block id<MTLLibrary> lib = nil;
    __block NSError *err = nil;
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [gDev newLibraryWithSource:MSL(kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {
              o[i] = i ^ 0x55u;
          })
                       options:nil
             completionHandler:^(id<MTLLibrary> l, NSError *e) {
                 lib = l;
                 err = e;
                 dispatch_semaphore_signal(s);
             }];
    if (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)))
        timeoutf("async newLibraryWithSource completion handler did not fire in 30 s");
    CHECK(lib, "async compile: %s", errstr(err).UTF8String);
    __block id<MTLComputePipelineState> ps = nil;
    [gDev newComputePipelineStateWithFunction:mkfn(lib, @"k")
                            completionHandler:^(id<MTLComputePipelineState> p, NSError *e) {
                                ps = p;
                                err = e;
                                dispatch_semaphore_signal(s);
                            }];
    if (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)))
        timeoutf("async compute pipeline completion handler did not fire in 30 s");
    CHECK(ps, "async compute pipeline: %s", errstr(err).UTF8String);
    __block id<MTLRenderPipelineState> rps = nil;
    [gDev newRenderPipelineStateWithDescriptor:rpd(@"vs_basic", @"fs_col", MTLPixelFormatRGBA8Unorm)
                             completionHandler:^(id<MTLRenderPipelineState> p, NSError *e) {
                                 rps = p;
                                 err = e;
                                 dispatch_semaphore_signal(s);
                             }];
    if (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)))
        timeoutf("async render pipeline completion handler did not fire in 30 s");
    CHECK(rps, "async render pipeline: %s", errstr(err).UTF8String);
    id<MTLBuffer> O = sbufv(1024 * 4, 0xee);
    run1d(ps, @[ O ], 1024, 64);
    for (uint32_t i = 0; i < 1024; i++)
        CHECK(((uint32_t *)O.contents)[i] == (i ^ 0x55u), "element %u", i);
    return okf("async library, compute pipeline and render pipeline creation ok");
}

static int t_compile_macros(void)
{
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.preprocessorMacros = @{ @"MULT" : @7, @"ADDV" : @"3u" };
    id<MTLLibrary> l = mklibo(MSL(kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {
                                  o[i] = i * MULT + ADDV;
                              }),
                              co);
    id<MTLBuffer> O = sbufv(1024 * 4, 0xee);
    run1d(mkcps(l, @"k"), @[ O ], 1024, 64);
    for (uint32_t i = 0; i < 1024; i++)
        CHECK(((uint32_t *)O.contents)[i] == i * 7 + 3, "element %u got %u", i, ((uint32_t *)O.contents)[i]);
    return okf("preprocessorMacros (number + string) ok");
}

static int t_pipeline_reflection(void)
{
    id<MTLLibrary> l = mklib(MSL(kernel void k(device const float *in [[buffer(0)]], device float *out [[buffer(1)]],
                                               texture2d<float> t [[texture(0)]], uint i [[thread_position_in_grid]]) {
        out[i] = in[i] + t.read(uint2(0, 0)).x;
    }));
    id<MTLFunction> fn = mkfn(l, @"k");
    CHECK(fn.functionType == MTLFunctionTypeKernel, "functionType %lu", (unsigned long)fn.functionType);
    MTLAutoreleasedComputePipelineReflection refl = nil;
    NSError *e = nil;
    id<MTLComputePipelineState> ps = [gDev newComputePipelineStateWithFunction:fn
                                                                       options:MTLPipelineOptionArgumentInfo |
                                                                               MTLPipelineOptionBufferTypeInfo
                                                                    reflection:&refl
                                                                         error:&e];
    CHECK(ps, "pipeline with reflection: %s", errstr(e).UTF8String);
    CHECK(refl, "reflection object nil");
    NSMutableString *s = [NSMutableString string];
    int found = 0;
    for (id<MTLBinding> b in refl.bindings) {
        [s appendFormat:@"%@:%lu:%lu ", b.name, (unsigned long)b.type, (unsigned long)b.index];
        if ([b.name isEqual:@"in"] && b.type == MTLBindingTypeBuffer && b.index == 0)
            found |= 1;
        if ([b.name isEqual:@"out"] && b.type == MTLBindingTypeBuffer && b.index == 1)
            found |= 2;
        if ([b.name isEqual:@"t"] && b.type == MTLBindingTypeTexture && b.index == 0)
            found |= 4;
    }
    CHECK(found == 7, "reflection bindings incomplete (mask %d): %s", found, s.UTF8String);
    return okf("reflection bindings: %s; tew=%lu maxTotal=%lu", s.UTF8String, (unsigned long)ps.threadExecutionWidth,
               (unsigned long)ps.maxTotalThreadsPerThreadgroup);
}

// ------------------------------------------------------------------ registry / main
typedef struct {
    const char *name;
    int (*fn)(void);
} TestEnt;
#define T(n) { #n, t_##n }
static const TestEnt kTests[] = {
    T(device_info),
    T(half_math), T(int8_16), T(int64), T(int_builtins), T(float_builtins),
    T(math_precise), T(math_fast), T(math_default), T(math_fastmath_off), T(vector_matrix), T(control_flow), T(private_array),
    T(tg_reduce_dyn_256), T(tg_reduce_dyn_1024), T(tg_reduce_static_1024),
    T(atomic_device), T(atomic_cas), T(atomic_threadgroup), T(atomic_float),
    T(simd_ops), T(quad_ops), T(simdgroup_matrix),
    T(grid_1d_nonuniform), T(grid_2d), T(grid_3d),
    T(struct_layout), T(constant_space), T(function_constants), T(setbytes_offsets), T(indirect_dispatch),
    T(argbuf_encoder), T(argbuf_tier2_encoder), T(argbuf_metal3_gpuaddress),
    T(tex_read_write), T(tex_write), T(tex_sample_compute), T(tex_2d_array), T(tex_3d), T(tex_buffer), T(tex_int_formats),
    T(tex_linear_buffer), T(tex_queries_gather), T(tex_cube_sample),
    T(buffer_256mb), T(buffer_private_blit), T(buffer_managed),
    T(many_cbs), T(multi_queue), T(completion_handlers), T(shared_event_gpu), T(event_gpu), T(shared_event_cpu_signal),
    T(shared_event_listener), T(fence_untracked), T(concurrent_dispatch),
    T(blit_buffer_copy_fill), T(blit_buffer_texture), T(blit_texture_texture), T(blit_generate_mipmaps), T(tex_cpu_managed),
    T(tex_cpu_shared),
    T(fmt_rgba8unorm), T(fmt_bgra8unorm), T(fmt_rgba8unorm_srgb), T(fmt_r8unorm), T(fmt_rg8unorm), T(fmt_r16float),
    T(fmt_rgba16float), T(fmt_r32float), T(fmt_rgba32float), T(fmt_r32uint), T(fmt_rgba16unorm), T(fmt_rgb10a2unorm),
    T(fmt_rg11b10float), T(fmt_depth32float), T(fmt_depth32float_stencil8), T(fmt_bc1), T(fmt_bc3),
    T(draw_indexed_u16), T(draw_indexed_u32), T(draw_instanced), T(draw_base_vertex_instance), T(vertex_descriptor),
    T(depth_test), T(depth_clear_value), T(stencil_test),
    T(blend_alpha), T(blend_additive), T(blend_constant), T(color_write_mask), T(mrt), T(msaa_resolve),
    T(sample_nearest_linear), T(sample_address_modes), T(sample_mip_lod), T(sample_compare),
    T(prim_points), T(prim_lines), T(prim_tri_strip), T(scissor_viewport), T(cull_winding), T(fill_mode_lines),
    T(load_action_load), T(frag_side_effects_discard), T(depth_only_pass), T(render_no_attachments),
    T(rtt_chain), T(render_array_slice), T(render_layered), T(render_cube_face), T(render_mip_level), T(perf_10k_tris),
    T(heap_automatic), T(heap_placement), T(heap_shared),
    T(compile_msl_2_4), T(compile_msl_3_0), T(compile_msl_3_1), T(compile_msl_3_2), T(compile_fastmath_off),
    T(compile_error), T(compile_async), T(compile_macros), T(pipeline_reflection),
};
static const int kNTests = (int)(sizeof kTests / sizeof kTests[0]);

static void onSignal(int sig)
{
    char b[300];
    int n = snprintf(b, sizeof b, "TEST %s FAIL crashed with signal %d (%s)\n", gCur, sig, strsignal(sig));
    write(1, b, (size_t)n);
    _exit(128 + sig);
}

static int runOne(const TestEnt *t)
{
    snprintf(gCur, sizeof gCur, "%s", t->name);
    gDet[0] = 0;
    gRng = 0x12345678u;
    int r;
    double t0 = now();
    stage("test-enter");
    @autoreleasepool {
        @try {
            r = t->fn();
        } @catch (NSException *ex) {
            NSString *n = ex.name;
            BOOL ours = [n isEqual:@"FAIL"] || [n isEqual:@"SKIP"] || [n isEqual:@"TIMEOUT"];
            r = [n isEqual:@"TIMEOUT"] ? R_TIMEOUT : [n isEqual:@"SKIP"] ? R_SKIP : R_FAIL;
            NSString *msg = ours ? ex.reason : [NSString stringWithFormat:@"ObjC exception %@: %@", n, ex.reason];
            snprintf(gDet, sizeof gDet, "%s", oneline(msg ?: @"(no reason)").UTF8String);
        }
        stage("test-pool-drain-enter");
    }
    stage("test-pool-drained");
    printf("TEST %s %s %s [%.0f ms]\n", t->name, kVerdict[r], gDet, (now() - t0) * 1000);
    fflush(stdout);
    return r;
}

// -p: one child process per test
static int runChildren(NSArray<NSString *> *names)
{
    char self[PATH_MAX];
    uint32_t sz = sizeof self;
    extern int _NSGetExecutablePath(char *, uint32_t *);
    if (_NSGetExecutablePath(self, &sz))
        return 2;
    const char *logdir = getenv("MTLSUITE_LOGDIR");
    double childTimeout = getenv("MTLSUITE_CHILD_TIMEOUT") ? atof(getenv("MTLSUITE_CHILD_TIMEOUT")) : 120;
    int tally[4] = { 0 }, nodev = 0;
    for (NSString *name in names) {
        int pfd[2];
        if (pipe(pfd))
            return 2;
        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, pfd[1], 1);
        posix_spawn_file_actions_adddup2(&fa, pfd[1], 2);
        posix_spawn_file_actions_addclose(&fa, pfd[0]);
        posix_spawn_file_actions_addclose(&fa, pfd[1]);
        char tstr[32];
        snprintf(tstr, sizeof tstr, "%g", gTimeout);
        const char *argv[] = { self, "-q", "-x", "-t", tstr, name.UTF8String, NULL };
        NSMutableArray *env = [NSMutableArray array];
        for (char **e = environ; *e; e++)
            if (!(logdir && !strncmp(*e, "NVMTL_LOG_PATH=", 15)))
                [env addObject:@(*e)];
        NSString *logPath = logdir ? [NSString stringWithFormat:@"%s/nvmtl-%@.log", logdir, name] : nil;
        if (logPath) {
            [env addObject:[@"NVMTL_LOG_PATH=" stringByAppendingString:logPath]];
            unlink(logPath.UTF8String);
        }
        const char **envp = calloc(env.count + 1, sizeof(char *));
        for (NSUInteger i = 0; i < env.count; i++)
            envp[i] = [env[i] UTF8String];
        pid_t pid;
        int rc = posix_spawn(&pid, self, &fa, NULL, (char *const *)argv, (char *const *)envp);
        posix_spawn_file_actions_destroy(&fa);
        free(envp);
        close(pfd[1]);
        if (rc) {
            printf("TEST %s FAIL posix_spawn: %s\n", name.UTF8String, strerror(rc));
            tally[R_FAIL]++;
            close(pfd[0]);
            continue;
        }
        NSMutableData *out = [NSMutableData data];
        double t0 = now();
        int timedOut = 0;
        for (;;) {
            double left = childTimeout - (now() - t0);
            if (left <= 0) {
                kill(pid, SIGKILL);
                timedOut = 1;
                break;
            }
            struct pollfd p = { pfd[0], POLLIN, 0 };
            int pr = poll(&p, 1, (int)fmin(left * 1000, 1000));
            if (pr > 0) {
                char b[4096];
                ssize_t n = read(pfd[0], b, sizeof b);
                if (n <= 0)
                    break;
                [out appendBytes:b length:(NSUInteger)n];
            }
        }
        close(pfd[0]);
        int st = 0;
        pid_t waited;
        do {
            waited = waitpid(pid, &st, WNOHANG);
            if (!waited) {
                if (now() - t0 >= childTimeout) {
                    kill(pid, SIGKILL);
                    timedOut = 1;
                    do { waited = waitpid(pid, &st, 0); } while (waited < 0 && errno == EINTR);
                    break;
                }
                poll(NULL, 0, 10);
            }
        } while (!waited || (waited < 0 && errno == EINTR));
        int waitError = waited < 0 ? errno : 0;
        printf("INFO CHILD %s pid=%d waited=%d status=%d wait_error=%d elapsed_ms=%.0f\n",
               name.UTF8String, pid, waited, st, waitError, (now() - t0) * 1000);
        NSString *txt = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"(non-UTF8 output)";
        NSString *prefix = [NSString stringWithFormat:@"TEST %@ ", name];
        NSString *testLine = nil;
        for (NSString *line in [txt componentsSeparatedByString:@"\n"]) {
            if (!line.length || [line hasPrefix:@"SUMMARY "] || [line hasPrefix:@"RESULT "])
                continue;
            if ([line hasPrefix:prefix])
                testLine = line;
            else if ([line hasPrefix:@"INFO "] || [line hasPrefix:@"TEST "])
                printf("%s\n", line.UTF8String);
            else
                printf("    | %s\n", line.UTF8String);
        }
        int r = R_FAIL;
        if (timedOut)
            testLine = [NSString stringWithFormat:@"TEST %@ TIMEOUT child exceeded %.0f s; SIGKILL requested%@", name, childTimeout,
                                                  testLine ? [@" last: " stringByAppendingString:testLine] : @""];
        else if (waited != pid)
            testLine = [NSString stringWithFormat:@"TEST %@ FAIL waitpid: %s", name, strerror(waitError)];
        else if (!testLine)
            testLine = [NSString stringWithFormat:@"TEST %@ FAIL child %s %d without a TEST line", name,
                                                  WIFSIGNALED(st) ? "died with signal" : "exited", WIFSIGNALED(st) ? WTERMSIG(st) : WEXITSTATUS(st)];
        NSString *rest = [testLine substringFromIndex:prefix.length];
        for (int k = 0; k < 4; k++)
            if ([rest hasPrefix:[NSString stringWithFormat:@"%s", kVerdict[k]]])
                r = k;
        if ((r == R_PASS || r == R_SKIP) && (!WIFEXITED(st) || WEXITSTATUS(st) != 0)) {
            testLine = [NSString stringWithFormat:@"TEST %@ FAIL child status %d after: %@", name, st, testLine];
            r = R_FAIL;
        }
        printf("%s\n", testLine.UTF8String);
        if ((r == R_FAIL || r == R_TIMEOUT) && logPath) {
            // plugin log: every line that looks like a failure reason, then the last few lines
            NSString *log = [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil];
            NSArray *lines = [log componentsSeparatedByString:@"\n"];
            NSRegularExpression *re =
                [NSRegularExpression regularExpressionWithPattern:@"FAIL|nvk-reason|[Ee]rror|ERROR|lost|LOST|refus|REFUS|abort|"
                                                                  @"unsupported|not supported|cannot|invalid|fault|FAULT|timeout|"
                                                                  @"TIMEOUT|-> -[0-9]"
                                                          options:0
                                                            error:nil];
            int shown = 0;
            NSUInteger tailFrom = lines.count > 6 ? lines.count - 6 : 0;
            for (NSUInteger i = 0; i < lines.count; i++) {
                NSString *ln = lines[i];
                if (!ln.length)
                    continue;
                BOOL hit = [re numberOfMatchesInString:ln options:0 range:NSMakeRange(0, ln.length)] > 0;
                if ((hit && shown < 30) || i >= tailFrom) {
                    printf("    log| %s\n", [ln substringToIndex:MIN(ln.length, (NSUInteger)600)].UTF8String);
                    shown += hit;
                }
            }
        }
        fflush(stdout);
        tally[r]++;
        // a child that found no NVIDIA device means NVK could not come up (GPU wedged / channels exhausted)
        if ([testLine containsString:@"no matching Metal device"]) {
            if (++nodev >= 3) {
                printf("ABORT: %d consecutive children found no Metal device - GPU unavailable, stopping the run\n", nodev);
                break;
            }
        } else
            nodev = 0;
    }
    printf("SUMMARY pass=%d fail=%d timeout=%d skip=%d\n", tally[0], tally[1], tally[2], tally[3]);
    printf("RESULT %s\n", tally[1] || tally[2] ? "FAIL" : "PASS");
    return tally[1] || tally[2] ? 1 : 0;
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        int list = 0, per = 0, exact = 0, quiet = 0;
        const char *filter = NULL, *exclude = NULL;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "-l"))
                list = 1;
            else if (!strcmp(argv[i], "-p"))
                per = 1;
            else if (!strcmp(argv[i], "-x"))
                exact = 1;
            else if (!strcmp(argv[i], "-q"))
                quiet = 1;
            else if (!strcmp(argv[i], "-t") && i + 1 < argc)
                gTimeout = atof(argv[++i]);
            else if (!strcmp(argv[i], "-e") && i + 1 < argc)
                exclude = argv[++i];
            else
                filter = argv[i];
        }
        NSMutableArray<NSString *> *sel = [NSMutableArray array];
        for (int i = 0; i < kNTests; i++)
            if (!filter || (exact ? !strcmp(kTests[i].name, filter) : strstr(kTests[i].name, filter) != NULL))
                if (!exclude || ![[@(exclude) componentsSeparatedByString:@","] containsObject:@(kTests[i].name)])
                    [sel addObject:@(kTests[i].name)];
        if (list) {
            for (NSString *n in sel)
                printf("%s\n", n.UTF8String);
            return 0;
        }
        if (!sel.count) {
            printf("no test matches '%s' (use -l)\n", filter);
            return 2;
        }
        if (per)
            return runChildren(sel);
        snprintf(gCur, sizeof gCur, "%s", filter ?: "all");
        stage("device-enumeration-enter");
        const char *want = getenv("MTLSUITE_DEVICE");
        for (id<MTLDevice> d in MTLCopyAllDevices()) {
            if (!quiet)
                printf("INFO device: %s (%s)\n", d.name.UTF8String, NSStringFromClass([d class]).UTF8String);
            BOOL m = want ? [d.name rangeOfString:@(want)].location != NSNotFound
                          : ([d.name rangeOfString:@"NVIDIA"].location != NSNotFound ||
                             [d.name rangeOfString:@"MX250"].location != NSNotFound);
            if (m && !gDev)
                gDev = d;
        }
        if (!gDev) {
            for (NSString *n in sel)
                printf("TEST %s FAIL no matching Metal device (NVMTL_ENABLE=1 set?)\n", n.UTF8String);
            printf("SUMMARY pass=0 fail=%lu timeout=0 skip=0\nRESULT FAIL\n", (unsigned long)sel.count);
            return 1;
        }
        if (!quiet)
            printf("INFO using: %s\n", gDev.name.UTF8String);
        stage("device-enumeration-return");
        gQ = [gDev newCommandQueueWithMaxCommandBufferCount:256];
        stage("queue-created");
        signal(SIGSEGV, onSignal);
        signal(SIGBUS, onSignal);
        signal(SIGILL, onSignal);
        signal(SIGABRT, onSignal);
        signal(SIGFPE, onSignal);
        int tally[4] = { 0 };
        for (int i = 0; i < kNTests; i++)
            if ([sel containsObject:@(kTests[i].name)])
                tally[runOne(&kTests[i])]++;
        printf("SUMMARY pass=%d fail=%d timeout=%d skip=%d\n", tally[0], tally[1], tally[2], tally[3]);
        printf("RESULT %s\n", tally[1] || tally[2] ? "FAIL" : "PASS");
        stage("main-return");
        return tally[1] || tally[2] ? 1 : 0;
    }
}
