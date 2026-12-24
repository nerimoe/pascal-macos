"""Sleep/wake policy around a failed cold resume, with the real PascalGPU methods and a model of GPU, ACPI and power management.
Usage: python3 test_cold_resume_retry.py REPO OUTPUT
"""
from pathlib import Path
import subprocess, sys
root, out = map(Path, sys.argv[1:]); out.mkdir(parents=True, exist_ok=True)
cpp = (root / 'kext/PascalGPU/PascalGPU.cpp').read_text()
def method(name):
    a = cpp.index(name); e = cpp.index('{', a) + 1; depth = 1
    while depth: depth += (cpp[e] == '{') - (cpp[e] == '}'); e += 1
    return cpp[a:e]
wake = cpp[cpp.index('static char gWake['):cpp.index('void PascalGPU::cbLog(')]
methods = wake + '\n'.join(method(n) for n in ['int32_t PascalGPU::powerDownLocked(', 'bool PascalGPU::repowerLocked(',
    'void PascalGPU::noteResumeFailure(', 'int32_t PascalGPU::resumeOnceLocked(', 'int32_t PascalGPU::powerUpLocked(',
    'void PascalGPU::resumeThread(', 'IOReturn PascalGPU::setPowerState('])
model = r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include "pascal_gpu_ffi.h"
static void sink(const char *, ...) {}
#define GLOG(...) sink(__VA_ARGS__)
#define OSDynamicCast(t, o) (dynamic_cast<t *>(o))
#define bcopy(s, d, n) memmove(d, s, n)
typedef int IOReturn; typedef void *thread_call_param_t; typedef void *thread_call_t;
enum { kIOReturnSuccess = 0, kIOPMAckImplied = 0, kIOPCIConfigVendorID = 0, kIOPCIConfigCommand = 4, kIOPCIConfigBaseAddress0 = 16,
       kIOPCICommandBusMaster = 4 };
struct OSObject { int refs = 1; virtual ~OSObject() {} void retain() { ++refs; } void release() { if (!--refs) delete this; } };
#define OSSafeReleaseNULL(p) do { if (p) (p)->release(); (p) = nullptr; } while (0)
struct OSString : OSObject { std::string s; static OSString *withCString(const char *c) { auto *o = new OSString; o->s = c; return o; } };
struct OSData : OSObject { uint32_t v = 0; unsigned getLength() { return 4; } const void *getBytesNoCopy() { return &v; } };
struct OSArray : OSObject { std::vector<OSObject *> v; ~OSArray() { for (auto *o : v) o->release(); }
    static OSArray *withCapacity(unsigned) { return new OSArray; } unsigned getCount() { return unsigned(v.size()); }
    OSObject *getObject(unsigned i) { return v[i]; } void setObject(OSObject *o) { o->retain(); v.push_back(o); } };
struct IOLock { bool held = false; };
void IOLockLock(IOLock *l) { assert(!l->held); l->held = true; } void IOLockUnlock(IOLock *l) { assert(l->held); l->held = false; }
void IOLockWakeup(IOLock *l, void *, bool) { assert(l->held); }
static uint64_t now = 1000; uint64_t uptimeMS() { return now; } void IOSleep(unsigned ms) { now += ms; }
struct IOPMrootDomain { uint32_t state = 0; OSObject *copyProperty(const char *) { auto *d = new OSData; d->v = state; return d; } } domain;
IOPMrootDomain *getPMRootDomain() { return &domain; }
bool bootArg(const char *) { return true; }
/* The card: power, config space and whether the next resume attempts fail. */
struct Card { bool power = true, armed = false, linkLost = false; uint32_t cfg[64], boot[64]; unsigned cycles = 0; } card;
void coldReset() { for (int i = 0; i < 64; i++) card.cfg[i] = i == 0 ? 0x1d1310de : i == 2 ? 0x030200a1 : 0; }
struct IOPCIDevice { uint32_t shadow[64] = {}; bool bm = false;
    uint32_t configRead32(unsigned o) { return card.power && !card.linkLost ? card.cfg[o / 4] : ~0u; }
    uint16_t configRead16(unsigned o) { return uint16_t(configRead32(o & ~3u) >> (o & 2 ? 16 : 0)); }
    void configWrite32(unsigned o, uint32_t v) { assert(card.power); if (o >= 4 && o != 8) card.cfg[o / 4] = v; }
    void configWrite16(unsigned o, uint16_t v) { assert(card.power); card.cfg[o / 4] = (card.cfg[o / 4] & 0xffff0000) | v; }
    void setBusMasterEnable(bool v) { if (card.power) card.cfg[1] = v ? card.cfg[1] | 4 : card.cfg[1] & ~4u; }
    void setMemoryEnable(bool) { if (card.power) card.cfg[1] |= 2; }
    IOReturn saveDeviceState() { for (int i = 0; i < 64; i++) shadow[i] = card.cfg[i]; return 0; }
    IOReturn restoreDeviceState() { for (int i = 1; i < 64; i++) card.cfg[i] = shadow[i]; return 0; } };
struct IOTimerEventSource { void cancelTimeout() {} void setTimeoutMS(unsigned) {} };
struct IOInterruptEventSource { void enable() {} void disable() {} };
struct PascalGPU;
static PascalGPU *queued;
struct PascalGPU {
    IOLock lockv; IOLock *fLock = &lockv; IOPCIDevice pci; IOPCIDevice *fPCI = &pci; IOTimerEventSource t; IOTimerEventSource *fPowerTimer = &t;
    IOInterruptEventSource iv; IOInterruptEventSource *fIrq = &iv; OSData rom; OSData *fVbios = &rom; OSArray dma; OSArray *fDma = &dma;
    bool fReady = true, fAsleep = false, fColdSleep = false, fD3Cold = true, fResumePending = false; char fSteps[512] = {};
    uint64_t fStepMark = 0, fResumeBegan = 0, fDmaBytes = 0, fColdDmaBytes = 0, fBackupBytes = 1, fSleepCount = 0, fWakeCount = 0, fVramDmaBalancedCount = 0, fVramRestartCount = 0, fSecureRestartCount = 0;
    unsigned fColdDmaBuffers = 0; uint32_t fSleepConfig[64] = {}, fResumeRetried = 0; OSArray *fResumeFailures = nullptr; thread_call_t fResumeCall = this;
    std::string state;
    ~PascalGPU() { OSSafeReleaseNULL(fResumeFailures); }
    void setProperty(const char *k, const char *v) { if (!strcmp(k, "SleepWakeState")) state = v; }
    void setProperty(const char *, uint64_t, unsigned) {} void setProperty(const char *, OSObject *) {}
    void noteSleep(uint64_t, uint64_t) {}
    uint32_t acpiCall(const char *m, int arg = -1) {
        if (!strcmp(m, "PGAR")) card.armed = arg;
        else if (!strcmp(m, "PGOF")) { card.power = false; }
        else if (!strcmp(m, "PGON")) { if (!card.power) { card.power = true; ++card.cycles; coldReset(); } }
        return 0;
    }
    void runtimeFailedLocked() { fReady = false; }
    int32_t powerDownLocked(bool cold = false), powerUpLocked(bool restartSecure = false), resumeOnceLocked(bool);
    bool repowerLocked(); void noteResumeFailure(unsigned, int32_t);
    static void resumeThread(thread_call_param_t, thread_call_param_t);
    IOReturn setPowerState(unsigned long, PascalGPU *);
};
typedef PascalGPU IOService;
void thread_call_enter(thread_call_t p) { queued = (PascalGPU *)p; }
/* The Rust core as far as its contract goes. */
static bool prepared, latched; static unsigned failures, resumes; static bool retryRefused;
int32_t pgpu_cold_prepare() { prepared = true; return PG_OK; } int32_t pgpu_suspend() { return PG_OK; }
int32_t pgpu_cold_resume_check(const uint8_t *, size_t, uint32_t) { assert(!(card.cfg[1] & 4)); return prepared && !latched ? PG_OK : PG_ERR; }
int32_t pgpu_cold_resume() { assert(card.cfg[1] & 4); ++resumes; if (failures) { --failures; latched = true; return PG_ERR; } prepared = false; return PG_OK; }
int32_t pgpu_cold_retry() { if (retryRefused || !prepared) return PG_ERR; latched = false; return PG_OK; }
int32_t pgpu_resume_check() { return PG_OK; } int32_t pgpu_resume() { if (failures) { --failures; return PG_ERR; } return PG_OK; } int32_t pgpu_pmu_restart_probe() { return PG_OK; }
void pgpu_sleep_failed() { latched = true; } void pgpu_irq_enable() {}
METHODS
static void sleepWake(PascalGPU &g) {
    g.setPowerState(0, nullptr); assert(!g.lockv.held);
    uint32_t saved[64]; for (int i = 0; i < 64; i++) saved[i] = card.cfg[i];
    if (card.armed) card.power = false;                                     // RP13._PS3
    if (!card.power) { card.power = true; coldReset(); for (int i = 1; i < 64; i++) card.cfg[i] = saved[i]; }   // _PS0, then IOPCIFamily
    queued = nullptr; g.setPowerState(1, nullptr); if (queued) PascalGPU::resumeThread(queued, nullptr); assert(!g.lockv.held);
}
static bool cutInSleep(PascalGPU &g) { g.setPowerState(0, nullptr); bool cut = card.armed; queued = nullptr; g.setPowerState(1, nullptr); if (queued) PascalGPU::resumeThread(queued, nullptr); return cut; }
static void start() { card = Card(); coldReset(); card.cfg[1] = 6; card.cfg[4] = 0xa3000000; card.cfg[15] = 0x10b; prepared = latched = retryRefused = false; failures = resumes = 0; }
int main() {
    for (unsigned n = 0; n < 5; n++) {             // the first n attempts fail
        start(); PascalGPU g; failures = n; sleepWake(g);
        bool ok = n < 3;
        assert(g.fReady == ok && g.fAsleep == !ok && resumes == (ok ? n + 1 : 3) && card.cycles == (ok ? n : 2));
        assert(g.state == (ok ? "awake" : "failed-resume-cold-restart-required"));
        assert((g.fResumeFailures ? g.fResumeFailures->getCount() : 0) == (n < 3 ? n : 3));
        assert(bool(card.cfg[1] & 4) == ok && card.cfg[4] == 0xa3000000 && card.cfg[15] == 0x10b && !card.armed);
        // Every later sleep cuts the power, working or not, and the EC's "GPU off" flag is cleared again after it.
        failures = 0; for (int i = 0; i < 3; i++) { assert(cutInSleep(g)); assert(!card.armed); }
        assert(g.fReady == ok);
    }
    { start(); PascalGPU g; failures = 9; retryRefused = true; sleepWake(g); assert(!g.fReady && resumes == 1 && cutInSleep(g)); }
    { start(); PascalGPU g; g.fReady = false; assert(cutInSleep(g) && !card.armed && !g.fReady); }     // failed at run time
    { start(); PascalGPU g; domain.state = 1; g.setPowerState(0, nullptr); assert(!card.armed); domain.state = 0; }   // hibernation
    { start(); PascalGPU g; g.fD3Cold = false; failures = 1; g.setPowerState(0, nullptr); assert(!card.armed); g.setPowerState(1, nullptr); assert(!g.fReady && card.cycles == 0); }
    { start(); PascalGPU g; g.setPowerState(0, nullptr); card.linkLost = true; card.power = true; g.setPowerState(1, nullptr); // link never came up
      PascalGPU::resumeThread(queued, nullptr); assert(!g.fReady && card.cycles == 2 && resumes == 0 && g.fResumeFailures->getCount() == 3); }
    { for (int i = 0; i < 400; i++) wakeLine(i, "0123456789012345678901234567890123456789", 40); assert(gWakeUsed < sizeof(gWake) && gWake[gWakeUsed] == 0 && strstr(gWake, "399 ")); }
    puts("PASS cold resume retry and power cut after a failure");
}
'''.replace('METHODS', methods.replace('IOReturn PascalGPU::setPowerState(unsigned long state, IOService *)', 'IOReturn PascalGPU::setPowerState(unsigned long state, PascalGPU *)'))
def run(label, text, ok):
    p = out / (label + '.cpp'); p.write_text(text)
    subprocess.run(['xcrun', 'clang++', '-std=c++20', '-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter', '-Wno-unused-function', '-O1', '-g', '-fsanitize=address,undefined',
                    '-I', str(root / 'rust/pascal-gpu-ffi/include'), str(p), '-o', str(out / label)], check=True)
    r = subprocess.run([str(out / label)], capture_output=True, text=True, timeout=20)
    assert (r.returncode == 0) == ok, (label, r.returncode, r.stdout, r.stderr[-1500:])
    if ok: print(r.stdout, end='')
run('retry', model, True)
old = 'if (fD3Cold && (!fReady || (fAsleep && fColdSleep)) && hibernate == 0)'; assert model.count(old) == 1
run('old-no-cut-after-failure', model.replace(old, 'if (fD3Cold && fReady && fAsleep && fColdSleep && hibernate == 0)'), False)
old = 'attempt == 3'; assert model.count(old) == 1
run('no-retry', model.replace(old, 'attempt == 1'), False)
