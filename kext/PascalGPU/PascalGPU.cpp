/*
 * PascalGPU: kernel driver for the NVIDIA GP108 (GeForce MX250).
 *
 * IOKit shell only; the GPU logic is Rust (rust/nvhw, rust/pascal-gpu-ffi).
 * At start it reads the VBIOS through the device's ACPI _ROM method (system
 * firmware on the laptop, an OpenCore SSDT in the lab VM), runs devinit and
 * the full bring-up (ACR/SEC2 secure boot, GR, golden context), then serves
 * the user-space interface in include/pascal_gpu_uapi.h.
 *
 * Fences complete with a non-stall interrupt (MSI); waiters sleep until it
 * arrives, with a short poll as a safety net. System memory handed to the GPU uses
 * DMA addresses from device-specific IODMACommands (identity mapped without an IOMMU).
 *
 * Boot arguments:
 *   -pgpu_off        do not attach
 *   -pgpu_nogr       stop after devinit (no ACR/GR, no user clients)
 *   -pgpu_forcepost  run devinit even if the GPU reports it is POSTed
 *   -pgpu_pmu        use the private trace-matched PMU build (MX250 VBIOS pinned)
 *   -pgpu_power      dynamic core Boost/idle policy (requires -pgpu_pmu)
 *   -pgpu_pmtest     administrator-only bounded retained-sleep test hook
 *   -pgpu_retained_s3 S3 keeps VRAM/engines in place instead of the cold backup (only where
 *                    the platform keeps the GPU powered through S3, such as the lab's QEMU)
 *   -pgpu_d3cold     cut the GPU's power in system sleep (needs SSDT-RP13PWR): cold backup, RP13._PS3
 *                    powers off, RP13._PS0 powers on, the GPU resumes in the background
 *   -pgpu_clienttrace log client exit stages to the serial console (diagnostic)
 *   -pgpu_gen1       leave the PCIe link at the 2.5 GT/s the VBIOS chose
 *   -pgpu_noirq      no MSI: fences are polled every millisecond
 */

#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/IOMapper.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOInterruptEventSource.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <kern/clock.h>
#include <kern/thread_call.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <libkern/c++/OSBoolean.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSArray.h>
#include <pexpert/pexpert.h>

#include "pascal_gpu_ffi.h"
#include "pascal_gpu_uapi.h"

#define GLOG(fmt, ...) IOLog("PascalGPU: " fmt "\n", ##__VA_ARGS__)

static bool gTraceClientExit = false;

static void traceClientExit(const void *client, const char *stage)
{
    if (gTraceClientExit)
        GLOG("client-exit: client=%p stage=%s", client, stage);
}

static const uint32_t kRomChunk = 0x1000;
static const uint32_t kRomMax = 0x80000;
static const uint64_t kDmaMask = 0x000000fffffff000ULL; /* 40-bit, page aligned */

class PascalGPU : public IOService {
    OSDeclareDefaultStructors(PascalGPU)

public:
    IOService *probe(IOService *provider, SInt32 *score) override;
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    void systemWillShutdown(IOOptionBits specifier) override;
    IOReturn setPowerState(unsigned long state, IOService *device) override;
    IOReturn setProperties(OSObject *properties) override;
    bool lockAwake(); /* success returns with fLock held */
    void runtimeFailedLocked(); /* caller holds fLock; DMA targets must remain retained */

    IOLock *lock() { return fLock; }
    bool ready() const { return fReady; }
    IOPCIDevice *pci() const { return fPCI; }
    IOReturn mapMemory(IOMemoryDescriptor *md, uint64_t maxSegment, IODMACommand **dma);

    /* Interrupt generation: read it before checking a fence, then sleepIrq() only
     * returns early once an interrupt arrived after that read. */
    bool irqOn() const { return fIrq != nullptr; }
    uint64_t irqGen();
    void sleepIrq(uint64_t gen, uint64_t deadline);

    static uint32_t cbCfgRead32(void *ctx, uint16_t off);
    static void cbCfgWrite32(void *ctx, uint16_t off, uint32_t v);
    static uint32_t cbBar0Read32(void *ctx, uint32_t off);
    static void cbBar0Write32(void *ctx, uint32_t off, uint32_t v);
    static void cbSleep(void *ctx, uint32_t ms);
    static void cbDelay(void *ctx, uint32_t us);
    static void cbLog(void *ctx, const uint8_t *msg, size_t len);
    static void cbSetNum(void *ctx, const uint8_t *p, size_t plen, uint64_t v, uint8_t bits);
    static void cbSetText(void *ctx, const uint8_t *p, size_t plen, const uint8_t *v, size_t vlen);
    static void cbSetFlag(void *ctx, const uint8_t *p, size_t plen, bool v);
    static bool cbDmaAlloc(void *ctx, uint64_t size, uint8_t **cpu, uint64_t *bus);
    static bool cbDmaFree(void *ctx, uint8_t *cpu, uint64_t bus, uint64_t size);
    static bool cbWindowCopy(void *ctx, uint32_t off, uint8_t *cpu, uint64_t len, bool write);
    static uint8_t *cbMemAlloc(void *ctx, uint64_t size);
    static void cbMemFree(void *ctx, uint8_t *cpu, uint64_t size);

private:
    IOPCIDevice *fPCI = nullptr;
    IOMemoryMap *fBar0 = nullptr;
    IOMemoryMap *fBar1 = nullptr;
    IOMemoryMap *fWindow = nullptr; /* BAR1 copy window (nvhw WIN_VA), write-combined */
    OSDictionary *fResult = nullptr;
    OSArray *fDma = nullptr;
    uint64_t fDmaBytes = 0;
    bool fDmaFailed = false;
    IOMapper *fMapper = nullptr;
    IOLock *fLock = nullptr;
    PgOps fOps = {};
    bool fReady = false;
    bool fAsleep = false;
    bool fColdSleep = false;
    uint64_t fBackupBytes = 0;
    char fSteps[512] = {};     /* sleep steps over 100 ms, see cbLog */
    uint64_t fStepMark = 0;    /* nonzero while powerDownLocked runs */
    OSArray *fSleepLog = nullptr;
    void noteSleep(uint64_t lockMS, uint64_t totalMS);
    bool fD3Cold = false;      /* -pgpu_d3cold */
    bool fResumePending = false; /* background cold resume queued, guarded by fLock */
    thread_call_t fResumeCall = nullptr;
    static void resumeThread(thread_call_param_t self, thread_call_param_t);
    uint32_t acpiCall(const char *method, int arg = -1);
    int32_t powerCycleLocked();
    uint32_t fSleepConfig[64] = {}; /* config space before the cold sleep, for repowerLocked */
    uint64_t fResumeBegan = 0;      /* nonzero while a wake runs, see cbLog */
    OSArray *fResumeFailures = nullptr;
    uint32_t fResumeRetried = 0;
    bool repowerLocked();
    int32_t resumeOnceLocked(bool restartSecure);
    void noteResumeFailure(unsigned attempt, int32_t rc);
    OSData *fVbios = nullptr;
    bool fPM = false;
    uint64_t fSleepCount = 0;
    uint64_t fWakeCount = 0;
    uint64_t fSecureRestartCount = 0;
    uint64_t fVramRestartCount = 0;
    uint64_t fVramDmaBalancedCount = 0;
    uint64_t fColdDmaBytes = 0;
    unsigned fColdDmaBuffers = 0;
    int32_t powerDownLocked(bool cold = false);
    int32_t powerUpLocked(bool restartSecure = false);
    IOWorkLoop *fWL = nullptr;
    IOInterruptEventSource *fIrq = nullptr;
    IOTimerEventSource *fPowerTimer = nullptr;
    unsigned fUtilTicks = 0;
    uint64_t fUtilBusy = 0, fUtilMark = 0;
    IOLock *fWaitLock = nullptr;
    uint64_t fIrqGen = 0;
    uint64_t fIrqCount = 0;

    void publish(const uint8_t *path, size_t plen, OSObject *value);
    OSData *readVbios();
    bool setupIrq();
    bool setupPowerTimer();
    void handlePowerTimer(IOTimerEventSource *src);
    void handleIrq(IOInterruptEventSource *src, int count);
};

OSDefineMetaClassAndStructors(PascalGPU, IOService)

extern "C" void pascal_rust_panic(const uint8_t *msg, size_t len)
{
    panic("PascalGPU: Rust panic: %.*s", (int)len, (const char *)msg);
}

static uint64_t uptimeMS()
{
    uint64_t ns;
    absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
    return ns / 1000000;
}

static bool bootArg(const char *name)
{
    char buf[8];
    return PE_parse_boot_argn(name, buf, sizeof(buf));
}

IOService *PascalGPU::probe(IOService *provider, SInt32 *score)
{
    if (bootArg("-pgpu_off")) {
        GLOG("disabled by -pgpu_off");
        return nullptr;
    }
    return IOService::probe(provider, score);
}

uint32_t PascalGPU::cbCfgRead32(void *ctx, uint16_t off)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (off > 0xffc || (off & 3))
        return 0xffffffff;
    return self->fPCI->extendedConfigRead32(off);
}

void PascalGPU::cbCfgWrite32(void *ctx, uint16_t off, uint32_t v)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (off <= 0xffc && !(off & 3))
        self->fPCI->extendedConfigWrite32(off, v);
}

uint32_t PascalGPU::cbBar0Read32(void *ctx, uint32_t off)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if ((uint64_t)off + 4 > self->fBar0->getLength() || (off & 3))
        return 0xffffffff;
    return *(volatile uint32_t *)(self->fBar0->getVirtualAddress() + off);
}

void PascalGPU::cbBar0Write32(void *ctx, uint32_t off, uint32_t v)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if ((uint64_t)off + 4 > self->fBar0->getLength() || (off & 3))
        return;
    *(volatile uint32_t *)(self->fBar0->getVirtualAddress() + off) = v;
}

void PascalGPU::cbSleep(void *, uint32_t ms) { IOSleep(ms); }
void PascalGPU::cbDelay(void *, uint32_t us) { IODelay(us); }

/* Bring-up messages: the kernel log of a boot is gone within a minute. */
static char gBoot[65536];
static size_t gBootUsed;
static bool gBootDone;
/* Messages of the running wake, or the latest ones since boot. Published only if an attempt or the runtime fails. */
static char gWake[6144];
static size_t gWakeUsed;

static void wakeLine(uint64_t ms, const char *msg, size_t len)
{
    if (len > 200)
        len = 200;
    if (gWakeUsed + len + 24 > sizeof(gWake)) {
        size_t drop = sizeof(gWake) / 2;
        while (drop < gWakeUsed && gWake[drop - 1] != '\n')
            drop++;
        gWakeUsed -= drop;
        bcopy(gWake + drop, gWake, gWakeUsed);
    }
    gWakeUsed += snprintf(gWake + gWakeUsed, sizeof(gWake) - gWakeUsed, "%llu %.*s\n", (unsigned long long)ms, (int)len, msg);
}

void PascalGPU::cbLog(void *ctx, const uint8_t *msg, size_t len)
{
    if (!gBootDone && gBootUsed + len + 24 < sizeof(gBoot)) {
        uint64_t ns = 0;
        absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
        gBootUsed += snprintf(gBoot + gBootUsed, sizeof(gBoot) - gBootUsed, "%llu %.*s\n", (unsigned long long)(ns / 1000), (int)len, (const char *)msg);
    }
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (self->fStepMark) {
        uint64_t now = uptimeMS();
        size_t used = strlen(self->fSteps);
        if (now - self->fStepMark >= 100)
            snprintf(self->fSteps + used, sizeof(self->fSteps) - used, " +%llu before '%.*s';",
                     (unsigned long long)(now - self->fStepMark), (int)(len < 48 ? len : 48), (const char *)msg);
        self->fStepMark = now;
    }
    wakeLine(uptimeMS() - self->fResumeBegan, (const char *)msg, len);
    IOLog("PascalGPU: %.*s\n", (int)len, (const char *)msg);
}

/* "A/B" -> fResult["A"]["B"]; consumes the caller's reference to value. */
void PascalGPU::publish(const uint8_t *path, size_t plen, OSObject *value)
{
    if (!value)
        return;
    OSDictionary *dict = fResult;
    size_t start = 0;
    char key[64];
    for (size_t i = 0; i <= plen; i++) {
        if (i < plen && path[i] != '/')
            continue;
        size_t klen = i - start;
        if (klen == 0 || klen >= sizeof(key))
            break;
        memcpy(key, path + start, klen);
        key[klen] = 0;
        start = i + 1;
        if (i == plen) {
            dict->setObject(key, value);
            break;
        }
        OSDictionary *child = OSDynamicCast(OSDictionary, dict->getObject(key));
        if (!child) {
            child = OSDictionary::withCapacity(8);
            if (!child)
                break;
            dict->setObject(key, child);
            child->release();
        }
        dict = child;
    }
    value->release();
}

void PascalGPU::cbSetNum(void *ctx, const uint8_t *p, size_t plen, uint64_t v, uint8_t bits)
{
    static_cast<PascalGPU *>(ctx)->publish(p, plen, OSNumber::withNumber(v, bits));
}

void PascalGPU::cbSetText(void *ctx, const uint8_t *p, size_t plen, const uint8_t *v, size_t vlen)
{
    char buf[128];
    size_t n = vlen < sizeof(buf) - 1 ? vlen : sizeof(buf) - 1;
    memcpy(buf, v, n);
    buf[n] = 0;
    static_cast<PascalGPU *>(ctx)->publish(p, plen, OSString::withCString(buf));
}

void PascalGPU::cbSetFlag(void *ctx, const uint8_t *p, size_t plen, bool v)
{
    OSBoolean *b = v ? kOSBooleanTrue : kOSBooleanFalse;
    b->retain();
    static_cast<PascalGPU *>(ctx)->publish(p, plen, b);
}

bool PascalGPU::cbDmaAlloc(void *ctx, uint64_t size, uint8_t **cpu, uint64_t *bus)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (self->fDmaFailed)
        return false;
    IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
        kernel_task, (IOOptionBits)kIODirectionInOut | (IOOptionBits)kIOMemoryPhysicallyContiguous, size, kDmaMask);
    if (!md)
        return false;
    if (md->prepare() != kIOReturnSuccess) {
        md->release();
        return false;
    }
    memset(md->getBytesNoCopy(), 0, size);
    IODMACommand *dma = nullptr;
    bool mapped = self->mapMemory(md, 0, &dma) == kIOReturnSuccess;
    IODMACommand::Segment64 seg = {};
    UInt64 off = 0;
    UInt32 count = 1;
    bool valid = mapped && dma->gen64IOVMSegments(&off, &seg, &count) == kIOReturnSuccess &&
        count == 1 && off == size && seg.fLength == size && seg.fIOVMAddr != 0 &&
        !(seg.fIOVMAddr & 4095) && seg.fIOVMAddr < (1ULL << 40) && size <= (1ULL << 40) - seg.fIOVMAddr;
    if (!valid || !self->fDma->setObject(dma)) {
        if ((dma && dma->clearMemoryDescriptor() != kIOReturnSuccess) || md->complete() != kIOReturnSuccess) {
            // Keep both owning references even if clear detached md before failing.
            self->fDmaFailed = true;
            self->runtimeFailedLocked();
            GLOG("internal DMA allocation cleanup failed; backing quarantined");
            return false;
        }
        if (dma)
            dma->release();
        md->release();
        return false;
    }
    self->fDmaBytes += size;
    self->setProperty("InternalDMABytes", self->fDmaBytes, 64);
    self->setProperty("InternalDMABuffers", self->fDma->getCount(), 32);
    *bus = seg.fIOVMAddr;
    *cpu = (uint8_t *)md->getBytesNoCopy();
    dma->release();
    md->release();
    return true;
}

/* Rust calls this only after quiescence, unmapping and a confirmed TLB flush. */
bool PascalGPU::cbDmaFree(void *ctx, uint8_t *cpu, uint64_t bus, uint64_t size)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (!self->fDma || !cpu || !size)
        return false;
    for (unsigned i = 0; i < self->fDma->getCount(); ++i) {
        IODMACommand *dma = OSDynamicCast(IODMACommand, self->fDma->getObject(i));
        IOBufferMemoryDescriptor *md = dma ? OSDynamicCast(IOBufferMemoryDescriptor,
            const_cast<IOMemoryDescriptor *>(dma->getMemoryDescriptor())) : nullptr;
        if (!md || md->getBytesNoCopy() != cpu || md->getLength() != size)
            continue;
        IODMACommand::Segment64 seg = {};
        UInt64 off = 0;
        UInt32 count = 1;
        if (dma->gen64IOVMSegments(&off, &seg, &count) != kIOReturnSuccess ||
            count != 1 || off != size || seg.fLength != size || seg.fIOVMAddr != bus)
            return false;
        md->retain();
        // Keep this reference on an IOKit failure, even if clear detached the descriptor.
        if (dma->clearMemoryDescriptor() != kIOReturnSuccess || md->complete() != kIOReturnSuccess)
            return false;
        self->fDma->removeObject(i);
        md->release();
        self->fDmaBytes -= size;
        self->setProperty("InternalDMABytes", self->fDmaBytes, 64);
        self->setProperty("InternalDMABuffers", self->fDma->getCount(), 32);
        return true;
    }
    return false;
}

/* One block with interrupts off: the kernel does not preserve a kext's SSE state across a
 * context switch, so the borrowed registers (and CR0.TS) are restored before anything else runs. */
static void streamBlock(uint8_t *dst, const uint8_t *src, size_t len, bool load)
{
    uint8_t save[64] __attribute__((aligned(16)));
    uint64_t flags, cr0;
    __asm__ volatile("pushfq; popq %0; cli; movq %%cr0, %1" : "=r"(flags), "=r"(cr0) :: "memory");
    if (cr0 & 8)
        __asm__ volatile("clts");
    __asm__ volatile("movaps %%xmm0, (%0); movaps %%xmm1, 16(%0); movaps %%xmm2, 32(%0); movaps %%xmm3, 48(%0)"
                     :: "r"(save) : "memory");
    for (; len; len -= 64, src += 64, dst += 64) {
        if (load)
            __asm__ volatile("movntdqa (%0), %%xmm0; movntdqa 16(%0), %%xmm1; movntdqa 32(%0), %%xmm2; movntdqa 48(%0), %%xmm3"
                             :: "r"(src) : "memory");
        else
            __asm__ volatile("movdqa (%0), %%xmm0; movdqa 16(%0), %%xmm1; movdqa 32(%0), %%xmm2; movdqa 48(%0), %%xmm3"
                             :: "r"(src) : "memory");
        if (load)
            __asm__ volatile("movdqa %%xmm0, (%0); movdqa %%xmm1, 16(%0); movdqa %%xmm2, 32(%0); movdqa %%xmm3, 48(%0)"
                             :: "r"(dst) : "memory");
        else
            __asm__ volatile("movntdq %%xmm0, (%0); movntdq %%xmm1, 16(%0); movntdq %%xmm2, 32(%0); movntdq %%xmm3, 48(%0)"
                             :: "r"(dst) : "memory");
    }
    __asm__ volatile("movaps (%0), %%xmm0; movaps 16(%0), %%xmm1; movaps 32(%0), %%xmm2; movaps 48(%0), %%xmm3"
                     :: "r"(save) : "memory");
    if (cr0 & 8)
        __asm__ volatile("movq %0, %%cr0" :: "r"(cr0) : "memory");
    if (flags & 0x200)
        __asm__ volatile("sti" ::: "memory");
}

bool PascalGPU::cbWindowCopy(void *ctx, uint32_t off, uint8_t *cpu, uint64_t len, bool write)
{
    PascalGPU *self = static_cast<PascalGPU *>(ctx);
    if (!self->fWindow || ((off | len | (uintptr_t)cpu) & 63) || off + len > self->fWindow->getLength())
        return false;
    uint8_t *win = (uint8_t *)self->fWindow->getVirtualAddress() + off;
    __asm__ volatile("mfence" ::: "memory");
    // One thread: parallel reads of the idle GPU were six times slower in total.
    for (uint64_t i = 0; i < len; i += 1024) {
        size_t n = len - i < 1024 ? len - i : 1024;
        if (write)
            streamBlock(win + i, cpu + i, n, false);
        else
            streamBlock(cpu + i, win + i, n, true);
    }
    __asm__ volatile("mfence" ::: "memory");
    return true;
}

uint8_t *PascalGPU::cbMemAlloc(void *ctx, uint64_t size)
{
    uint8_t *cpu = (uint8_t *)IOMallocAligned(size, 4096);
    if (cpu)
        static_cast<PascalGPU *>(ctx)->fBackupBytes += size;
    return cpu;
}

void PascalGPU::cbMemFree(void *ctx, uint8_t *cpu, uint64_t size)
{
    IOFreeAligned(cpu, size);
    static_cast<PascalGPU *>(ctx)->fBackupBytes -= size;
}

/* Keeps the last eight system sleeps in the registry: kernel log lines rarely survive a sleep. */
void PascalGPU::noteSleep(uint64_t lockMS, uint64_t totalMS)
{
    char line[600];
    snprintf(line, sizeof(line), "lock %llu ms, total %llu ms, %llu bytes;%s", (unsigned long long)lockMS,
             (unsigned long long)totalMS, (unsigned long long)fBackupBytes, fSteps);
    OSArray *next = OSArray::withCapacity(8);
    OSString *s = OSString::withCString(line);
    if (next && s) {
        unsigned n = fSleepLog ? fSleepLog->getCount() : 0;
        for (unsigned i = n > 7 ? n - 7 : 0; i < n; i++)
            next->setObject(fSleepLog->getObject(i));
        next->setObject(s);
        setProperty("SleepLog", next);
        OSSafeReleaseNULL(fSleepLog);
        fSleepLog = next;
        next = nullptr;
    }
    OSSafeReleaseNULL(next);
    OSSafeReleaseNULL(s);
}

/* Integer result of a method on the GPU's ACPI device; ~0 when it is missing or fails. */
uint32_t PascalGPU::acpiCall(const char *method, int arg)
{
    IOACPIPlatformDevice *acpi = OSDynamicCast(IOACPIPlatformDevice, fPCI->getProperty("acpi-device"));
    UInt32 value = ~0u;
    if (!acpi)
        return value;
    OSObject *param = arg < 0 ? nullptr : OSNumber::withNumber((unsigned long long)arg, 32);
    IOReturn rc = acpi->evaluateInteger(method, &value, param ? &param : nullptr, param ? 1 : 0);
    OSSafeReleaseNULL(param);
    return rc == kIOReturnSuccess ? value : ~0u;
}

/* Called from start/client threads, never a gated work-loop recovery callback. */
IOReturn PascalGPU::mapMemory(IOMemoryDescriptor *md, uint64_t maxSegment, IODMACommand **dma)
{
    *dma = IODMACommand::withSpecification(IODMACommand::OutputHost64,
        40, maxSegment, IODMACommand::kMapped, 0, 4096, fMapper);
    // On failure the caller still owns md and the command, including partial mappings.
    return *dma ? (*dma)->setMemoryDescriptor(md) : kIOReturnNoMemory;
}

/* Reads the VBIOS through ACPI _ROM(offset, length) in 4 KiB chunks. */
OSData *PascalGPU::readVbios()
{
    IOACPIPlatformDevice *acpi = OSDynamicCast(IOACPIPlatformDevice, fPCI->getProperty("acpi-device"));
    if (!acpi) {
        GLOG("no ACPI companion for the GPU; cannot read _ROM");
        return nullptr;
    }
    OSData *rom = OSData::withCapacity(256 * 1024);
    if (!rom)
        return nullptr;
    for (uint32_t off = 0; off < kRomMax; off += kRomChunk) {
        OSNumber *a0 = OSNumber::withNumber(off, 32);
        OSNumber *a1 = OSNumber::withNumber(kRomChunk, 32);
        OSObject *params[2] = { a0, a1 };
        OSObject *res = nullptr;
        IOReturn rc = (a0 && a1) ? acpi->evaluateObject("_ROM", &res, params, 2) : kIOReturnNoMemory;
        OSSafeReleaseNULL(a0);
        OSSafeReleaseNULL(a1);
        OSData *chunk = OSDynamicCast(OSData, res);
        if (rc != kIOReturnSuccess || !chunk) {
            GLOG("_ROM(0x%x) failed: 0x%x", off, rc);
            OSSafeReleaseNULL(res);
            break;
        }
        uint32_t n = chunk->getLength();
        if (n > kRomChunk)
            n = kRomChunk;
        if (n > 1 || off == 0)
            rom->appendBytes(chunk->getBytesNoCopy(), n);
        res->release();
        if (n < kRomChunk)
            break;
    }
    GLOG("read %u bytes of VBIOS from ACPI _ROM", rom->getLength());
    // Bare-metal _ROM answers every offset of its padded region; keep only the image chain.
    size_t chain = pgpu_vbios_chain_len((const uint8_t *)rom->getBytesNoCopy(), rom->getLength());
    if (chain >= 512 && chain < rom->getLength()) {
        OSData *trimmed = OSData::withBytes(rom->getBytesNoCopy(), (unsigned int)chain);
        if (!trimmed) {
            rom->release();
            return nullptr;
        }
        GLOG("trimmed VBIOS to its %u-byte image chain", (unsigned)chain);
        rom->release();
        rom = trimmed;
    }
    if (rom->getLength() < 512) {
        rom->release();
        return nullptr;
    }
    return rom;
}

uint64_t PascalGPU::irqGen()
{
    IOLockLock(fWaitLock);
    uint64_t g = fIrqGen;
    IOLockUnlock(fWaitLock);
    return g;
}

void PascalGPU::sleepIrq(uint64_t gen, uint64_t deadline)
{
    IOLockLock(fWaitLock);
    if (fIrqGen == gen)
        IOLockSleepDeadline(fWaitLock, &fIrqGen, deadline, THREAD_UNINT);
    IOLockUnlock(fWaitLock);
}

/* Work-loop context (may take the GPU lock). */
void PascalGPU::handleIrq(IOInterruptEventSource *, int)
{
    IOLockLock(fLock);
    if (fReady && !fAsleep) {
        pgpu_irq();
        if (pgpu_runtime_failed())
            runtimeFailedLocked();
    }
    IOLockUnlock(fLock);
    IOLockLock(fWaitLock);
    fIrqGen++;
    uint64_t n = ++fIrqCount;
    IOLockWakeup(fWaitLock, &fIrqGen, false);
    IOLockUnlock(fWaitLock);
    if ((n & 0xffff) == 1) {
        if (OSNumber *num = OSNumber::withNumber(n, 64)) {
            setProperty("InterruptCount", num);
            num->release();
        }
    }
}

/* MSI through a work-loop event source. Without one the driver keeps polling. */
bool PascalGPU::setupIrq()
{
    int msi = -1;
    for (int i = 0; msi < 0; i++) {
        int type = 0;
        if (fPCI->getInterruptType(i, &type) != kIOReturnSuccess)
            break;
        if (type & kIOInterruptTypePCIMessaged)
            msi = i;
    }
    if (msi < 0) {
        GLOG("no MSI interrupt source; fences stay polled");
        return false;
    }
    fWaitLock = IOLockAlloc();
    fWL = IOWorkLoop::workLoop();
    if (!fWaitLock || !fWL)
        return false;
    IOInterruptEventSource *src = IOInterruptEventSource::interruptEventSource(
        this, OSMemberFunctionCast(IOInterruptEventAction, this, &PascalGPU::handleIrq), fPCI, msi);
    if (!src || fWL->addEventSource(src) != kIOReturnSuccess) {
        OSSafeReleaseNULL(src);
        GLOG("MSI event source failed; fences stay polled");
        return false;
    }
    IOLockLock(fLock);
    pgpu_irq_enable();
    IOLockUnlock(fLock);
    src->enable();
    fIrq = src;
    GLOG("MSI (interrupt index %d) enabled", msi);
    return true;
}

void PascalGPU::handlePowerTimer(IOTimerEventSource *src)
{
    IOLockLock(fLock);
    if (fReady && !fAsleep) {
        pgpu_power_tick();
        if (++fUtilTicks >= 10) {   // once a second: busy share of the GPU timer since the last report
            fUtilTicks = 0;
            uint64_t busy = pgpu_busy_ns(), mark = pgpu_busy_mark_ns();
            if (fUtilMark && mark > fUtilMark && busy >= fUtilBusy) {
                uint64_t pct = (busy - fUtilBusy) * 100 / (mark - fUtilMark);
                setProperty("PascalGPUUtilization", pct > 100 ? 100 : pct, 32);
            }
            fUtilBusy = busy;
            fUtilMark = mark;
        }
        if (pgpu_runtime_failed())
            runtimeFailedLocked();
        else
            src->setTimeoutMS(100);
    }
    IOLockUnlock(fLock);
}

bool PascalGPU::setupPowerTimer()
{
    if (!fWL)
        fWL = IOWorkLoop::workLoop();
    if (!fWL)
        return false;
    IOTimerEventSource *src = IOTimerEventSource::timerEventSource(
        this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &PascalGPU::handlePowerTimer));
    if (!src || fWL->addEventSource(src) != kIOReturnSuccess) {
        OSSafeReleaseNULL(src);
        return false;
    }
    fPowerTimer = src;
    src->setTimeoutMS(100);
    return true;
}

bool PascalGPU::lockAwake()
{
    IOLockLock(fLock);
    while (fReady && fAsleep)
        IOLockSleep(fLock, &fAsleep, THREAD_UNINT);
    if (!fReady) {
        IOLockUnlock(fLock);
        return false;
    }
    return true;
}

void PascalGPU::runtimeFailedLocked()
{
    fPCI->setBusMasterEnable(false);
    fReady = false;
    if (fPowerTimer)
        fPowerTimer->cancelTimeout();
    if (fIrq)
        fIrq->disable();
    IOLockWakeup(fLock, &fAsleep, false);
    setProperty("SleepWakeState", "failed-runtime-cold-restart-required");
    setProperty("RuntimeLog", gWake);
    GLOG("device runtime failed: DMA disabled, allocations quarantined; cold restart required");
}

int32_t PascalGPU::powerDownLocked(bool cold)
{
    if (fAsleep || !fReady)
        return fReady ? PG_OK : PG_NO_DEVICE;
    fAsleep = true;
    if (fPowerTimer)
        fPowerTimer->cancelTimeout();
    if (cold) {
        fColdDmaBytes = fDmaBytes;
        fColdDmaBuffers = fDma->getCount();
        for (unsigned i = 0; i < 64; i++)
            fSleepConfig[i] = fPCI->configRead32(i * 4);
    }
    uint64_t began = fStepMark = uptimeMS();
    fSteps[0] = 0;
    int32_t rc = cold ? ((fPCI->configRead16(kIOPCIConfigCommand) & kIOPCICommandBusMaster)
                         ? pgpu_cold_prepare() : PG_BRINGUP_FAILED) : pgpu_suspend();
    fStepMark = 0;
    if (fIrq)
        fIrq->disable();
    fPCI->setBusMasterEnable(false);
    if (rc != PG_OK) {
        pgpu_sleep_failed();
        fReady = false;
        IOLockWakeup(fLock, &fAsleep, false);
    } else {
        fColdSleep = cold;
        if (cold) {
            setProperty("ColdPrepareMS", uptimeMS() - began, 32);
            setProperty("ColdBackupBytes", fBackupBytes, 64);
        }
        setProperty("SuspendCount", ++fSleepCount, 64);
    }
    setProperty("SleepWakeState", rc == PG_OK ? (cold ? "cold-sleep-backed-up" : "retained-sleep") : "failed-suspend");
    GLOG("sleep: rc=%d; bus mastering off, clients frozen", rc);
    return rc;
}

/* Power off and on again between two attempts at a cold resume. DMA is off, the backup stays in system memory. */
bool PascalGPU::repowerLocked()
{
    fPCI->setBusMasterEnable(false);
    bool saved = fPCI->configRead32(kIOPCIConfigVendorID) == 0x1d1310de
        && fPCI->configRead32(kIOPCIConfigBaseAddress0) == fSleepConfig[4] && fPCI->saveDeviceState() == kIOReturnSuccess;
    acpiCall("PGAR", 1);
    uint32_t off = acpiCall("PGOF");
    IOSleep(500);
    uint32_t on = acpiCall("PGON");
    acpiCall("PGAR", 0);
    if (saved)
        fPCI->restoreDeviceState();
    bool alive = fPCI->configRead32(kIOPCIConfigVendorID) == 0x1d1310de;
    // What the restore did not cover; the command register last and without bus mastering.
    for (unsigned i = 63; alive && i > 1; i--)
        if (fPCI->configRead32(i * 4) != fSleepConfig[i])
            fPCI->configWrite32(i * 4, fSleepConfig[i]);
    if (alive)
        fPCI->configWrite16(kIOPCIConfigCommand, fSleepConfig[1] & 0xffff & ~kIOPCICommandBusMaster);
    bool good = alive && fPCI->configRead32(kIOPCIConfigBaseAddress0) == fSleepConfig[4];
    GLOG("wake: power cycled, off %u, on %u, PGQY 0x%08x, config %s", off, on, acpiCall("PGQY"), good ? "restored" : "LOST");
    return good;
}

/* Keeps the last four failed attempts with their messages in the registry. */
void PascalGPU::noteResumeFailure(unsigned attempt, int32_t rc)
{
    char line[160];
    snprintf(line, sizeof(line), "wake %llu attempt %u failed: rc %d, id 0x%08x, BAR0 0x%08x, PGQY 0x%08x",
             (unsigned long long)fWakeCount + 1, attempt, rc, fPCI->configRead32(kIOPCIConfigVendorID),
             fPCI->configRead32(kIOPCIConfigBaseAddress0), acpiCall("PGQY"));
    GLOG("%s", line);
    wakeLine(uptimeMS() - fResumeBegan, line, strlen(line));
    OSArray *next = OSArray::withCapacity(4);
    OSString *s = OSString::withCString(gWake);
    if (next && s) {
        unsigned n = fResumeFailures ? fResumeFailures->getCount() : 0;
        for (unsigned i = n > 3 ? n - 3 : 0; i < n; i++)
            next->setObject(fResumeFailures->getObject(i));
        next->setObject(s);
        setProperty("ResumeFailures", next);
        OSSafeReleaseNULL(fResumeFailures);
        fResumeFailures = next;
        next = nullptr;
    }
    OSSafeReleaseNULL(next);
    OSSafeReleaseNULL(s);
    gWakeUsed = 0;
    gWake[0] = 0;
}

int32_t PascalGPU::resumeOnceLocked(bool restartSecure)
{
    int32_t rc = PG_NO_DEVICE;
    if (fPCI->configRead32(kIOPCIConfigVendorID) == 0x1d1310de) {
        fPCI->setBusMasterEnable(false);
        fPCI->setMemoryEnable(true);
        if (!(fPCI->configRead16(kIOPCIConfigCommand) & kIOPCICommandBusMaster))
            rc = fColdSleep ? (fVbios ? pgpu_cold_resume_check((const uint8_t *)fVbios->getBytesNoCopy(), fVbios->getLength(),
                                                                   bootArg("-pgpu_gen1") ? PG_KEEP_LINK : 0) : PG_BAD_VBIOS)
                            : pgpu_resume_check();
        if (rc == PG_OK) {
            GLOG("wake: preflight verified with bus mastering off; cold=%u", fColdSleep);
            fPCI->setBusMasterEnable(true);
            rc = fColdSleep ? pgpu_cold_resume() : restartSecure ? pgpu_pmu_restart_probe() : pgpu_resume();
        }
    }
    return rc;
}

int32_t PascalGPU::powerUpLocked(bool restartSecure)
{
    if (!fAsleep || !fReady)
        return fReady ? PG_OK : PG_NO_DEVICE;
    // The PCI parent has already restored config space before this callback.
    uint64_t began = uptimeMS();
    gWakeUsed = 0;
    gWake[0] = 0;
    fResumeBegan = began ? began : 1;
    int32_t rc = PG_NO_DEVICE;
    unsigned attempt = 1;
    for (;; attempt++) {
        rc = resumeOnceLocked(restartSecure);
        if (rc == PG_OK)
            break;
        noteResumeFailure(attempt, rc);
        // Only a cold sleep left a backup to start again from. Clients keep waiting in lockAwake().
        if (!fColdSleep || !fD3Cold || attempt == 3)
            break;
        repowerLocked();
        if (pgpu_cold_retry() != PG_OK)
            break;
    }
    fResumeBegan = 0;
    if (rc == PG_OK && attempt > 1)
        setProperty("ResumeRetried", ++fResumeRetried, 32);
    if (rc == PG_OK && fColdSleep) {
        GLOG("cold resume: DMA balance %u/%llu -> %u/%llu under GPU lock", fColdDmaBuffers,
             (unsigned long long)fColdDmaBytes, fDma->getCount(), (unsigned long long)fDmaBytes);
        if (fColdDmaBytes != fDmaBytes || fColdDmaBuffers != fDma->getCount())
            rc = PG_ERR;
        else
            setProperty("VramDmaBalancedCount", ++fVramDmaBalancedCount, 64);
    }
    if (rc == PG_OK) {
        fAsleep = false;
        if (restartSecure)
            setProperty("SecureRestartCount", ++fSecureRestartCount, 64);
        if (fColdSleep) {
            setProperty("ColdResumeMS", uptimeMS() - began, 32);
            setProperty("VramRestartCount", ++fVramRestartCount, 64);
        }
        fColdSleep = false;
        if (fIrq) {
            pgpu_irq_enable();
            fIrq->enable();
        }
        if (fPowerTimer)
            fPowerTimer->setTimeoutMS(100);
        setProperty("ResumeCount", ++fWakeCount, 64);
    } else {
        fPCI->setBusMasterEnable(false);
        pgpu_sleep_failed();
        fReady = false;
    }
    setProperty("SleepWakeState", rc == PG_OK ? "awake" : "failed-resume-cold-restart-required");
    IOLockWakeup(fLock, &fAsleep, false);
    GLOG("wake: rc=%d; %s", rc, rc == PG_OK ? "clients resumed" : "device offline, cold restart required");
    return rc;
}

/* Background half of a D3cold wake: clients wait in lockAwake(), the rest of the system does not. */
void PascalGPU::resumeThread(thread_call_param_t param, thread_call_param_t)
{
    PascalGPU *self = static_cast<PascalGPU *>(param);
    IOLockLock(self->fLock);
    if (self->fResumePending) {
        self->fResumePending = false;
        self->acpiCall("PGAR", 0);
        self->setProperty("PowerCutStatus", self->acpiCall("PGQY"), 32);
        self->powerUpLocked();
    }
    IOLockUnlock(self->fLock);
}

/* Test hook: the sleep path's power cut while the system stays awake. Cold backup done, DMA off. */
int32_t PascalGPU::powerCycleLocked()
{
    uint32_t before[64];
    for (unsigned i = 0; i < 64; i++)
        before[i] = fPCI->configRead32(i * 4);
    if (fPCI->saveDeviceState() != kIOReturnSuccess)
        return PG_ERR;
    acpiCall("PGAR", 1);
    uint64_t began = uptimeMS();
    uint32_t off = acpiCall("PGOF");
    uint64_t offMS = uptimeMS() - began;
    uint32_t dead = fPCI->configRead32(kIOPCIConfigVendorID);
    GLOG("power cycle: PGOF=%u in %llu ms, vendor reads 0x%08x, PGQY=0x%08x", off, offMS, dead, acpiCall("PGQY"));
    IOSleep(1000);
    began = uptimeMS();
    uint32_t on = acpiCall("PGON");
    uint64_t onMS = uptimeMS() - began;
    acpiCall("PGAR", 0);
    uint32_t alive = fPCI->configRead32(kIOPCIConfigVendorID);
    uint32_t bar = fPCI->configRead32(kIOPCIConfigBaseAddress0);
    IOReturn restored = fPCI->restoreDeviceState();
    GLOG("power cycle: PGON=%u in %llu ms, vendor reads 0x%08x, BAR0 before restore 0x%08x, restore 0x%x",
         on, onMS, alive, bar, restored);
    setProperty("PowerCycleOffMS", offMS, 32);
    setProperty("PowerCycleOnMS", onMS, 32);
    setProperty("PowerCycleDeadVendor", dead, 32);
    setProperty("PowerCycleBar0AfterOn", bar, 32);
    setProperty("PowerCutStatus", acpiCall("PGQY"), 32);
    for (unsigned i = 0; i < 64; i++) {
        uint32_t now = fPCI->configRead32(i * 4);
        if (now != before[i])
            GLOG("power cycle: config 0x%02x 0x%08x -> 0x%08x", i * 4, before[i], now);
    }
    bool same = true;
    for (unsigned i = 4; i < 10; i++)
        same = same && fPCI->configRead32(i * 4) == before[i];
    return off == 0 && on == 0 && alive == 0x1d1310de && same ? PG_OK : PG_ERR;
}

IOReturn PascalGPU::setPowerState(unsigned long state, IOService *)
{
    uint64_t began = uptimeMS();
    IOLockLock(fLock);
    uint64_t locked = uptimeMS();
    if (state == 0) {
        fResumePending = false; // asleep again before the background resume started: the backup is still good
        uint32_t hibernate = 0;
        // XNU publishes a native UInt32 OSData before regular sleep callbacks.
        if (IOPMrootDomain *root = getPMRootDomain()) {
            OSObject *value = root->copyProperty("IOHibernateState");
            if (value) {
                OSData *data = OSDynamicCast(OSData, value);
                if (!data || data->getLength() != sizeof(hibernate)) {
                    value->release();
                    pgpu_sleep_failed();
                    runtimeFailedLocked();
                    IOLockUnlock(fLock);
                    return kIOPMAckImplied;
                }
                bcopy(data->getBytesNoCopy(), &hibernate, sizeof(hibernate));
                value->release();
            }
        }
        if (hibernate > 2) {
            pgpu_sleep_failed();
            runtimeFailedLocked();
            IOLockUnlock(fLock);
            return kIOPMAckImplied;
        }
        // Every system sleep backs up VRAM and unloads the secure engines first: a laptop powers the dGPU off in
        // S3 as in S4, and the cold resume also holds when the power stayed on (it re-checks POST and layout).
        const bool cold = hibernate == 1 || fD3Cold || !bootArg("-pgpu_retained_s3");
        GLOG("system sleep: XNU hibernate state %u, %s", hibernate, cold ? "cold" : "retained (-pgpu_retained_s3)");
        powerDownLocked(cold);
        // Backup complete, or a device given up on, which must not stay powered through the sleep: RP13._PS3 may
        // cut the power.
        if (fD3Cold && (!fReady || (fAsleep && fColdSleep)) && hibernate == 0)
            acpiCall("PGAR", 1);
        noteSleep(locked - began, uptimeMS() - began);
    } else if (fD3Cold && (!fReady || (fAsleep && fColdSleep))) {
        fResumePending = true;
        thread_call_enter(fResumeCall);
    } else
        powerUpLocked();
    IOLockUnlock(fLock);
    return kIOPMAckImplied;
}

/* Administrator-only retained-state qualification; no claim of ACPI/D3 sleep. */
IOReturn PascalGPU::setProperties(OSObject *properties)
{
    OSDictionary *d = OSDynamicCast(OSDictionary, properties);
    OSNumber *ms = d ? OSDynamicCast(OSNumber, d->getObject("PascalRetainedSleepTestMS")) : nullptr;
    OSBoolean *restart = d ? OSDynamicCast(OSBoolean, d->getObject("PascalSecureRestartTest")) : nullptr;
    OSBoolean *vram = d ? OSDynamicCast(OSBoolean, d->getObject("PascalVramRestartTest")) : nullptr;
    OSBoolean *cycle = d ? OSDynamicCast(OSBoolean, d->getObject("PascalPowerCycleTest")) : nullptr;
    OSBoolean *copy = d ? OSDynamicCast(OSBoolean, d->getObject("PascalColdCopyTest")) : nullptr;
    if (!ms && !restart && !vram && !cycle && !copy)
        return IOService::setProperties(properties);
    if (!bootArg("-pgpu_pmtest") || IOUserClient::clientHasPrivilege(current_task(), kIOClientPrivilegeAdministrator) != kIOReturnSuccess)
        return kIOReturnNotPrivileged;
    uint64_t delay = ms ? ms->unsigned64BitValue() : 0;
    if ((ms && (delay < 100 || delay > 10000)) || (restart && (!restart->isTrue() || ms || vram))
        || (vram && (!vram->isTrue() || ms || restart)) || ((cycle || copy) && (ms || restart || vram)))
        return kIOReturnBadArgument;
    IOLockLock(fLock);
    if (!fReady || fAsleep) {
        IOLockUnlock(fLock);
        return kIOReturnNotReady;
    }
    int32_t rc = powerDownLocked(vram || cycle || copy);
    noteSleep(0, 0);
    if (rc == PG_OK) {
        if (vram) {
            rc = (fPCI->configRead16(kIOPCIConfigCommand) & kIOPCICommandBusMaster)
                ? PG_BRINGUP_FAILED : pgpu_cold_loss_probe();
            GLOG("cold test: loss injection with bus mastering off, rc=%d", rc);
        }
        if (cycle)
            rc = powerCycleLocked();
        if (ms)
            IOSleep((unsigned)delay);
        if (rc == PG_OK)
            rc = powerUpLocked(restart != nullptr);
        else {
            pgpu_sleep_failed();
            runtimeFailedLocked();
        }
    }
    IOLockUnlock(fLock);
    return rc == PG_OK ? kIOReturnSuccess : kIOReturnError;
}

bool PascalGPU::start(IOService *provider)
{
    if (!IOService::start(provider))
        return false;
    gTraceClientExit = bootArg("-pgpu_clienttrace");
    fPCI = OSDynamicCast(IOPCIDevice, provider);
    if (!fPCI)
        return false;
    fPCI->retain();
    fMapper = IOMapper::copyMapperForDevice(fPCI);
    if (!fMapper) {
        IOMapper::checkForSystemMapper();
        fMapper = IOMapper::gSystem;
        if (fMapper)
            fMapper->retain();
    }
    setProperty("DMAMapping", fMapper ? "IODMACommand/IOMapper" : "IODMACommand/identity");
    fResult = OSDictionary::withCapacity(16);
    fDma = OSArray::withCapacity(64);
    fLock = IOLockAlloc();
    if (!fResult || !fDma || !fLock)
        return false;
    GLOG("start, Rust core %s", (const char *)pgpu_version());

    fPCI->setMemoryEnable(true);
    fPCI->setBusMasterEnable(true);
    fBar0 = fPCI->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress0, kIOMapInhibitCache);
    fBar1 = fPCI->mapDeviceMemoryWithRegister(kIOPCIConfigBaseAddress1, kIOMapInhibitCache);
    // A descriptor of its own, so the cache mode does not depend on the uncached map of all of BAR1.
    if (IODeviceMemory *regs = fPCI->getDeviceMemoryWithRegister(kIOPCIConfigBaseAddress1)) {
        if (IODeviceMemory *win = regs->getLength() >= 0x4200000
                ? IODeviceMemory::withRange(regs->getPhysicalSegment(0, nullptr, kIOMemoryMapperNone) + 0x4000000, 0x200000) : nullptr) {
            fWindow = win->createMappingInTask(kernel_task, 0, kIOMapAnywhere | kIOMapWriteCombineCache);
            win->release();
        }
    }
    fResumeCall = thread_call_allocate(resumeThread, this);
    fD3Cold = fResumeCall && bootArg("-pgpu_d3cold");
    if (!fBar0 || !fBar1) {
        GLOG("BAR map failed (bar0 %p bar1 %p)", fBar0, fBar1);
        return false;
    }

    fOps = (PgOps){
        .ctx = this,
        .cfg_read32 = cbCfgRead32,
        .cfg_write32 = cbCfgWrite32,
        .bar0_read32 = cbBar0Read32,
        .bar0_write32 = cbBar0Write32,
        .bar0_len = fBar0->getLength(),
        .bar1 = (uint8_t *)fBar1->getVirtualAddress(),
        .bar1_len = fBar1->getLength(),
        .sleep_ms = cbSleep,
        .delay_us = cbDelay,
        .log = cbLog,
        .set_num = cbSetNum,
        .set_text = cbSetText,
        .set_flag = cbSetFlag,
        .dma_alloc = cbDmaAlloc,
        .dma_free = cbDmaFree,
        .window_copy = cbWindowCopy,
        .mem_alloc = cbMemAlloc,
        .mem_free = cbMemFree,
    };

    int32_t rc = PG_BAD_VBIOS;
    OSData *vbios = fVbios = readVbios();
    if (vbios) {
        uint32_t flags = 0;
        if (bootArg("-pgpu_nogr"))
            flags |= PG_SKIP_GR;
        if (bootArg("-pgpu_forcepost"))
            flags |= PG_FORCE_DEVINIT;
        if (bootArg("-pgpu_gen1"))
            flags |= PG_KEEP_LINK;
        if (bootArg("-pgpu_pmu"))
            flags |= PG_PMU;
        if (bootArg("-pgpu_power"))
            flags |= PG_POWER;
        IOLockLock(fLock);
        rc = pgpu_init(&fOps, (const uint8_t *)vbios->getBytesNoCopy(), vbios->getLength(), flags);
        IOLockUnlock(fLock);
    }
    fReady = rc == PG_OK && !fDmaFailed && !bootArg("-pgpu_nogr");
    GLOG("bring-up rc=%d, %s", rc, fReady ? "ready for clients" : "not serving clients");
    bool msi = fReady && !bootArg("-pgpu_noirq") && setupIrq();
    fResult->setObject("MSI", msi ? kOSBooleanTrue : kOSBooleanFalse);
    bool power = fReady && bootArg("-pgpu_power") && setupPowerTimer();
    if (fReady && bootArg("-pgpu_power") && !power) {
        GLOG("power timer unavailable; refusing clients");
        fReady = false;
        rc = PG_BRINGUP_FAILED;
    }
    fResult->setObject("DynamicCorePower", power ? kOSBooleanTrue : kOSBooleanFalse);

    if (fReady) {
        // D0 is requested for S3 too; whether the platform keeps it is not assumed (see setPowerState).
        IOReturn pm = fPCI->enablePCIPowerManagement(kPCIPMCSPowerStateD0);
        static IOPMPowerState states[2] = {
            {1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
            {1, kIOPMDeviceUsable | kIOPMPowerOn, kIOPMPowerOn, kIOPMPowerOn, 0, 0, 0, 0, 0, 0, 0, 0},
        };
        PMinit();
        fPM = true;
        provider->joinPMtree(this);
        if (pm == kIOReturnSuccess)
            pm = registerPowerDriver(this, states, 2);
        if (pm == kIOReturnSuccess)
            pm = changePowerStateTo(1);
        if (pm != kIOReturnSuccess) {
            GLOG("power registration failed: 0x%x; refusing clients", pm);
            IOLockLock(fLock);
            powerDownLocked();
            fReady = false;
            IOLockUnlock(fLock);
            rc = PG_BRINGUP_FAILED;
        }
        setProperty("SleepWakeState", fReady ? "awake" : "failed-pm-registration");
        setProperty("SuspendCount", (unsigned long long)0, 64);
        setProperty("ResumeCount", (unsigned long long)0, 64);
        setProperty("SecureRestartCount", (unsigned long long)0, 64);
        setProperty("VramRestartCount", (unsigned long long)0, 64);
        setProperty("VramDmaBalancedCount", (unsigned long long)0, 64);
    }
    if (!fReady)
        fPCI->setBusMasterEnable(false);
    OSNumber *n;
    if ((n = OSNumber::withNumber((uint64_t)(int64_t)rc, 32))) { fResult->setObject("BringupResult", n); n->release(); }
    OSString *v;
    if ((v = OSString::withCString((const char *)pgpu_version()))) { fResult->setObject("RustCoreVersion", v); v->release(); }
    setProperty("PascalGPU", fResult);
    gBootDone = true;
    PgInfo info = {};
    if (!fReady || pgpu_query_info(&info) != PG_OK || !(info.caps & PG_CAP_COMPRESSION))
        setProperty("BringupLog", gBoot);
    // System Information names the card and its VRAM from these IOPCIDevice properties.
    static const char kModel[] = "NVIDIA GeForce MX250";
    fPCI->setProperty("model", (void *)kModel, sizeof(kModel));
    if (OSNumber *vram = OSDynamicCast(OSNumber, fResult->getObject("VRAMBytes")))
        if (vram->unsigned64BitValue())
            fPCI->setProperty("VRAM,totalMB", vram->unsigned64BitValue() >> 20, 32);
    setProperty("IOUserClientClass", "PascalGPUUserClient");
    registerService();
    return true;
}

void PascalGPU::systemWillShutdown(IOOptionBits specifier)
{
    if (fLock) {
        IOLockLock(fLock);
        int32_t rc = powerDownLocked();
        fReady = false;
        IOLockWakeup(fLock, &fAsleep, false);
        IOLockUnlock(fLock);
        GLOG("shutdown: rc=%d; timer stopped, DMA disabled, clients blocked", rc);
    }
    IOService::systemWillShutdown(specifier);
}

void PascalGPU::stop(IOService *provider)
{
    GLOG("stop");
    IOLockLock(fLock);
    powerDownLocked();
    fReady = false;
    IOLockWakeup(fLock, &fAsleep, false);
    IOLockUnlock(fLock);
    if (fPM) {
        PMstop();
        fPM = false;
    }
    if (fPowerTimer) {
        fPowerTimer->cancelTimeout();
        fPowerTimer->disable();
        fWL->removeEventSource(fPowerTimer);
        OSSafeReleaseNULL(fPowerTimer);
    }
    if (fIrq) {
        fIrq->disable();
        fWL->removeEventSource(fIrq);
        OSSafeReleaseNULL(fIrq);
    }
    OSSafeReleaseNULL(fWL);
    OSSafeReleaseNULL(fBar1);
    OSSafeReleaseNULL(fWindow);
    OSSafeReleaseNULL(fBar0);
    OSSafeReleaseNULL(fResult);
    OSSafeReleaseNULL(fVbios);
    OSSafeReleaseNULL(fPCI);
    /* fDma and fLock stay: the GPU may still reference that memory */
    IOService::stop(provider);
}

/* ------------------------------------------------------------------ user client */

struct PgMem {
    IOMemoryDescriptor *md;       /* SYSMEM, or the client's own pages (flags 0) */
    IODMACommand *dma;
    uint64_t vram;                /* VRAM address, if in one piece */
    uint64_t size;
    uint64_t align;
    uint32_t flags;
    uint32_t pieces;              /* VRAM in this many pieces */
    struct PgPiece *piece;
};

struct PgPiece {
    uint64_t vram;
    uint64_t size;
};

static const uint32_t kMaxPieces = 16;

static void vramFree(PgMem &m)
{
    if (!m.piece) {
        pgpu_vram_free(m.vram, m.size, m.align);
        return;
    }
    for (uint32_t i = 0; i < m.pieces; i++)
        pgpu_vram_free(m.piece[i].vram, m.piece[i].size, m.align);
    IOFree(m.piece, sizeof(PgPiece) * kMaxPieces);
    m.piece = nullptr;
    m.pieces = 0;
}

/* Nothing needs a VRAM object to be contiguous: only page tables see its address. One large free range is not
 * certain on a 2 GB card that has been in use for a while, and system memory instead is ten times slower. */
static bool vramAlloc(PgMem &m)
{
    if (pgpu_vram_alloc(m.size, m.align, &m.vram) == PG_OK)
        return true;
    const uint64_t unit = 2ULL << 20, spare = 32ULL << 20; /* page tables and channels still need room */
    uint64_t total = 0, largest = pgpu_vram_runs(&total);
    if (m.size < 2 * unit || m.align > unit || total < m.size + spare)
        return false;
    m.piece = (PgPiece *)IOMallocZero(sizeof(PgPiece) * kMaxPieces);
    if (!m.piece)
        return false;
    m.align = unit;
    uint64_t left = (m.size + unit - 1) / unit * unit;
    while (left && largest && m.pieces < kMaxPieces) {
        PgPiece &e = m.piece[m.pieces];
        e.size = largest < left ? largest : left;
        if (pgpu_vram_alloc(e.size, unit, &e.vram) != PG_OK)
            break;
        left -= e.size;
        m.pieces++;
        largest = pgpu_vram_runs(&total);
    }
    if (!left)
        return true;
    vramFree(m);
    return false;
}

static const uint32_t kMaxMem = 8192;

class PascalGPUUserClient : public IOUserClient {
    OSDeclareDefaultStructors(PascalGPUUserClient)

public:
    bool initWithTask(task_t owningTask, void *securityToken, UInt32 type, OSDictionary *properties) override;
    bool start(IOService *provider) override;
    IOReturn clientClose() override;
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *dispatch,
                            OSObject *target, void *reference) override;
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override;
    void free() override;

private:
    PascalGPU *fGPU = nullptr;
    int32_t fSpace = -1;
    PgMem *fMem = nullptr;
    PgBinding *fBindings = nullptr;
    PgBinding *fBindingsNext = nullptr; /* scratch for the next update; both arrays hold fBindingCap entries */
    uint32_t fBindingCount = 0;
    uint32_t fBindingCap = 0;
    uint32_t fMemLow = 1;               /* no free handle below this one */
    task_t fTask = nullptr;
    uint64_t fChanEpoch[PGPU_MAX_CHANNELS] = {}; /* zero = unowned; changes on numeric-id reuse */
    uint64_t fNextChanEpoch = 0;
    bool ownsChan(uint32_t c) const { return c < PGPU_MAX_CHANNELS && fChanEpoch[c] != 0; }
    /* Serialises this client's calls: a Metal process calls in from several threads at once.
     * Lock order: fLock before fGPU->lock(). WAIT releases both before sleeping. */
    IOLock *fLock = nullptr;

    IOReturn dispatch(uint32_t selector, IOExternalMethodArguments *args);
    void teardown();
    IOReturn doInfo(struct pgpu_info *out);
    IOReturn doMemNew(const pgpu_mem_new_in *in, pgpu_mem_new_out *out);
    IOReturn doMemImport(const pgpu_mem_import_in *in, pgpu_mem_new_out *out);
    uint32_t freeHandle();
    IOReturn mapMem(PgMem &m, uint32_t h);
    IOReturn doMemFree(uint32_t h);
    IOReturn doBind(const pgpu_vm_bind *in);
    IOReturn doUnbind(const pgpu_vm_unbind *in);
    IOReturn prepareBindings(uint64_t va, uint64_t size, uint32_t handle, uint32_t *count);
    void commitBindings(uint32_t count);
    void freeBindings();
    IOReturn checkSpaceIdle();
    IOReturn doWait(const pgpu_wait_in *in, pgpu_wait_out *out);
};

OSDefineMetaClassAndStructors(PascalGPUUserClient, IOUserClient)

bool PascalGPUUserClient::initWithTask(task_t owningTask, void *securityToken, UInt32 type, OSDictionary *properties)
{
    if (type != PGPU_UC_TYPE)
        return false;
    fTask = owningTask;
    return IOUserClient::initWithTask(owningTask, securityToken, type, properties);
}

/* PascalAccel attaches this client to itself (app sandboxes judge a user client by
 * its provider and allow IOAccelerators): the GPU is then the PascalGPU next to it
 * on the same PCI device.
 */
static PascalGPU *pascalGPUFor(IOService *provider)
{
    if (PascalGPU *gpu = OSDynamicCast(PascalGPU, provider))
        return gpu;
    IOService *pci = provider ? provider->getProvider() : nullptr;
    PascalGPU *found = nullptr;
    if (OSIterator *it = pci ? pci->getClientIterator() : nullptr) {
        while (OSObject *o = it->getNextObject())
            if ((found = OSDynamicCast(PascalGPU, o)))
                break;
        it->release();
    }
    return found;
}

bool PascalGPUUserClient::start(IOService *provider)
{
    fGPU = pascalGPUFor(provider);
    if (fGPU)
        fGPU->retain(); /* PascalAccel's provider is a sibling, not this GPU. */
    if (!fGPU || !fGPU->ready() || !IOUserClient::start(provider))
        return false;
    fLock = IOLockAlloc();
    if (!fLock)
        return false;
    fMem = (PgMem *)IOMallocZero(sizeof(PgMem) * kMaxMem);
    if (!fMem)
        return false;
    if (!fGPU->lockAwake())
        return false;
    fSpace = pgpu_space_new();
    if (fSpace < 0 && pgpu_runtime_failed())
        fGPU->runtimeFailedLocked(); /* Partial VMM creation retains its page tables. */
    IOLockUnlock(fGPU->lock());
    return fSpace >= 0;
}

void PascalGPUUserClient::teardown()
{
    traceClientExit(this, "teardown-enter");
    if (!fGPU || !fLock)
        return;
    traceClientExit(this, "client-lock-wait");
    IOLockLock(fLock);
    traceClientExit(this, "gpu-lock-wait");
    bool hardware = fGPU->lockAwake();
    traceClientExit(this, "space-free-begin");
    bool quarantine = fSpace >= 0 && (!hardware || pgpu_space_free((uint32_t)fSpace) != PG_OK);
    traceClientExit(this, "space-free-end");
    if (quarantine && hardware)
        fGPU->runtimeFailedLocked();
    fSpace = -1;
    bzero(fChanEpoch, sizeof(fChanEpoch));
    if (quarantine) {
        // shortcut: retain the table and all DMA/VRAM references until cold restart.
        fMem = nullptr;
    }
    traceClientExit(this, "memory-cleanup-begin");
    if (fMem) {
        for (uint32_t i = 1; i < kMaxMem; i++) {
            PgMem &m = fMem[i];
            if (m.md) {
                if (m.dma->clearMemoryDescriptor() != kIOReturnSuccess || m.md->complete() != kIOReturnSuccess) {
                    fGPU->runtimeFailedLocked();
                    // Keep the table's owning references, even if clear already detached md.
                    fMem = nullptr;
                    break;
                }
                m.dma->release();
                m.md->release();
            } else if (hardware && m.size) {
                vramFree(m);
            }
        }
        if (fMem) {
            IOFree(fMem, sizeof(PgMem) * kMaxMem);
            fMem = nullptr;
        }
    }
    traceClientExit(this, "memory-cleanup-end");
    freeBindings(); /* Ownership metadata has no DMA references. */
    if (hardware)
        IOLockUnlock(fGPU->lock());
    IOLockUnlock(fLock);
    traceClientExit(this, "teardown-return");
}

void PascalGPUUserClient::free()
{
    traceClientExit(this, "free-enter");
    if (fMem || fBindings || fSpace >= 0)
        teardown(); /* A failed start may never receive clientClose(). */
    if (fLock) {
        IOLockFree(fLock);
        fLock = nullptr;
    }
    if (fGPU) {
        fGPU->release();
        fGPU = nullptr;
    }
    traceClientExit(this, "super-free-begin");
    IOUserClient::free();
    // The object may have been deallocated: never access this after super::free().
}

IOReturn PascalGPUUserClient::clientClose()
{
    traceClientExit(this, "client-close-enter");
    teardown();
    if (!isInactive()) {
        traceClientExit(this, "terminate-begin");
        terminate();
        traceClientExit(this, "terminate-end");
    }
    traceClientExit(this, "client-close-return");
    return kIOReturnSuccess;
}

IOReturn PascalGPUUserClient::clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory)
{
    if (!fLock)
        return kIOReturnNotReady;
    IOReturn r = kIOReturnBadArgument;
    IOLockLock(fLock);
    if (fMem && type != 0 && type < kMaxMem && fMem[type].md && fMem[type].flags == PGPU_MEM_SYSMEM) {
        fMem[type].md->retain();
        *memory = fMem[type].md;
        *options = 0;
        r = kIOReturnSuccess;
    }
    IOLockUnlock(fLock);
    return r;
}

IOReturn PascalGPUUserClient::doInfo(struct pgpu_info *out)
{
    PgInfo pi = {};
    if (!fGPU->lockAwake())
        return kIOReturnNotReady;
    int32_t rc = pgpu_query_info(&pi);
    if (rc != PG_OK) {
        IOLockUnlock(fGPU->lock());
        return kIOReturnNotReady;
    }
    bzero(out, sizeof(*out));
    IOPCIDevice *pci = fGPU->pci();
    out->uapi_version = PGPU_UAPI_VERSION;
    out->chipset = pi.chipset;
    out->revision = pi.revision;
    out->sm = 61;
    out->vendor_id = pci->configRead16(kIOPCIConfigVendorID);
    out->device_id = pci->configRead16(kIOPCIConfigDeviceID);
    out->pci_bus = pci->getBusNumber();
    out->pci_dev = pci->getDeviceNumber();
    out->pci_func = pci->getFunctionNumber();
    out->pci_revision = pci->configRead8(kIOPCIConfigRevisionID);
    out->gpc_count = pi.gpc_count;
    out->tpc_count = pi.tpc_count;
    out->cls_compute = 0xc1c0;
    out->cls_eng3d = 0xc197;
    out->cls_copy = 0xc1b5;
    out->cls_m2mf = 0xa140;
    out->cls_eng2d = 0x902d;
    out->cls_gpfifo = 0xc06f;
    out->caps = (pi.caps & PG_CAP_COMPRESSION) ? PGPU_CAP_COMPRESSION : 0;
    out->vram_size = pi.vram_size;
    out->bar1_size = pi.bar1_size;
    out->va_start = pi.va_start;
    out->va_end = pi.va_end;
    strlcpy(out->chip_name, "GP108", sizeof(out->chip_name));
    strlcpy(out->device_name, "NVIDIA GeForce MX250", sizeof(out->device_name));
    IOLockUnlock(fGPU->lock());
    return kIOReturnSuccess;
}

uint32_t PascalGPUUserClient::freeHandle()
{
    uint32_t h = fMemLow;
    while (h < kMaxMem && (fMem[h].md || fMem[h].size))
        h++;
    fMemLow = h;
    return h < kMaxMem ? h : 0;
}

/* Wires m.md and maps it for the GPU; releases it on failure. */
IOReturn PascalGPUUserClient::mapMem(PgMem &m, uint32_t h)
{
    if (!m.md)
        return kIOReturnNoMemory;
    if (m.md->prepare() != kIOReturnSuccess) {
        m.md->release();
        return kIOReturnNoMemory;
    }
    if (fGPU->mapMemory(m.md, 4096, &m.dma) != kIOReturnSuccess) {
        if ((m.dma && m.dma->clearMemoryDescriptor() != kIOReturnSuccess) || m.md->complete() != kIOReturnSuccess) {
            fMem[h] = m; /* Retain unpublished backing until cold restart. */
            fGPU->runtimeFailedLocked();
            return kIOReturnError;
        }
        if (m.dma)
            m.dma->release();
        m.md->release();
        return kIOReturnNoMemory;
    }
    return kIOReturnSuccess;
}

IOReturn PascalGPUUserClient::doMemImport(const pgpu_mem_import_in *in, pgpu_mem_new_out *out)
{
    if (!in->size || in->size > (256ULL << 20) || ((in->addr | in->size) & 4095) || in->addr + in->size < in->addr)
        return kIOReturnBadArgument;
    const uint32_t h = freeHandle();
    if (!h)
        return kIOReturnNoResources;
    PgMem m = {};
    m.size = in->size;
    m.align = 4096;
    m.md = IOMemoryDescriptor::withAddressRange(in->addr, in->size, kIODirectionInOut, fTask);
    IOReturn r = mapMem(m, h);
    if (r != kIOReturnSuccess)
        return r;
    fMem[h] = m;
    out->handle = h;
    out->pad = 0;
    out->size = in->size;
    return kIOReturnSuccess;
}

IOReturn PascalGPUUserClient::doMemNew(const pgpu_mem_new_in *in, pgpu_mem_new_out *out)
{
    uint64_t align = in->align < 4096 ? 4096 : in->align;
    uint64_t size = (in->size + 4095) & ~4095ULL;
    if (size == 0 || size > (1ULL << 32) || (align & (align - 1)))
        return kIOReturnBadArgument;
    const uint32_t h = freeHandle();
    if (!h)
        return kIOReturnNoResources;
    PgMem m = {};
    m.size = size;
    m.align = align;
    m.flags = in->flags;
    if (in->flags == PGPU_MEM_SYSMEM) {
        IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
            kernel_task, (IOOptionBits)kIODirectionInOut | (IOOptionBits)kIOMemoryKernelUserShared, size, kDmaMask);
        m.md = md;
        IOReturn r = mapMem(m, h);
        if (r != kIOReturnSuccess)
            return r;
        memset(md->getBytesNoCopy(), 0, size);
    } else if (in->flags == PGPU_MEM_VRAM) {
        if (!vramAlloc(m))
            return kIOReturnNoMemory;
    } else {
        return kIOReturnBadArgument;
    }
    fMem[h] = m;
    out->handle = h;
    out->pad = 0;
    out->size = size;
    return kIOReturnSuccess;
}

IOReturn PascalGPUUserClient::doMemFree(uint32_t h)
{
    if (h == 0 || h >= kMaxMem || !(fMem[h].md || fMem[h].size))
        return kIOReturnBadArgument;
    for (uint32_t i = 0; i < fBindingCount; ++i)
        if (fBindings[i].handle == h)
            return kIOReturnBusy; /* Unbind and flush before releasing backing memory. */
    PgMem &m = fMem[h];
    if (m.md) {
        if (m.dma->clearMemoryDescriptor() != kIOReturnSuccess || m.md->complete() != kIOReturnSuccess) {
            fGPU->runtimeFailedLocked();
            return kIOReturnError;
        }
        m.dma->release();
        m.md->release();
    } else {
        vramFree(m);
    }
    bzero(&m, sizeof(m));
    if (h < fMemLow)
        fMemLow = h;
    return kIOReturnSuccess;
}

/* Writes the updated table to fBindingsNext; commitBindings() makes it current. */
IOReturn PascalGPUUserClient::prepareBindings(uint64_t va, uint64_t size, uint32_t handle, uint32_t *count)
{
    if (fBindingCount + 2 > fBindingCap && fBindingCap < PG_MAX_BINDINGS) {
        const uint32_t cap = fBindingCap ? fBindingCap * 2 : 1024;
        const size_t bytes = cap * sizeof(PgBinding);
        PgBinding *a = (PgBinding *)IOMallocZero(bytes), *b = (PgBinding *)IOMallocZero(bytes);
        if (!a || !b) {
            if (a)
                IOFree(a, bytes);
            if (b)
                IOFree(b, bytes);
            return kIOReturnNoMemory;
        }
        const uint32_t n = fBindingCount;
        if (n)
            memcpy(a, fBindings, n * sizeof(PgBinding));
        freeBindings();
        fBindings = a;
        fBindingsNext = b;
        fBindingCap = cap;
        fBindingCount = n;
    }
    int32_t n = pgpu_bindings_replace(fBindings, fBindingCount, fBindingsNext, fBindingCap, va, size, handle);
    if (n < 0)
        return n == PG_BAD_ARGS ? kIOReturnBadArgument : kIOReturnNoResources;
    *count = (uint32_t)n;
    return kIOReturnSuccess;
}

void PascalGPUUserClient::commitBindings(uint32_t count)
{
    PgBinding *old = fBindings;
    fBindings = fBindingsNext;
    fBindingsNext = old;
    fBindingCount = count;
}

void PascalGPUUserClient::freeBindings()
{
    if (fBindings)
        IOFree(fBindings, fBindingCap * sizeof(PgBinding));
    if (fBindingsNext)
        IOFree(fBindingsNext, fBindingCap * sizeof(PgBinding));
    fBindings = fBindingsNext = nullptr;
    fBindingCount = fBindingCap = 0;
}

IOReturn PascalGPUUserClient::checkSpaceIdle()
{
    int32_t idle = pgpu_space_idle((uint32_t)fSpace);
    if (idle < 0) {
        fGPU->runtimeFailedLocked();
        return kIOReturnError;
    }
    return idle ? kIOReturnSuccess : kIOReturnBusy;
}

IOReturn PascalGPUUserClient::doBind(const pgpu_vm_bind *in)
{
    uint32_t h = in->handle;
    if (h == 0 || h >= kMaxMem || !(fMem[h].md || fMem[h].size))
        return kIOReturnBadArgument;
    PgMem &m = fMem[h];
    if ((in->mem_offset | in->va | in->size) & 0xfff || in->size == 0 || in->mem_offset > m.size || in->size > m.size - in->mem_offset)
        return kIOReturnBadArgument;
    uint32_t count = 0;
    IOReturn status = prepareBindings(in->va, in->size, h, &count);
    if (status != kIOReturnSuccess)
        return status;
    int32_t rc = PG_OK;
    if (!fGPU->lockAwake())
        return kIOReturnNotReady;
    for (uint32_t i = 0; i < fBindingCount; ++i) {
        const PgBinding &b = fBindings[i];
        if (b.va < in->va + in->size && in->va < b.va + b.size) {
            status = checkSpaceIdle();
            break;
        }
    }
    if (status != kIOReturnSuccess) {
        IOLockUnlock(fGPU->lock());
        return status;
    }
    if (m.md) {
        uint64_t pages[64];
        uint64_t off = 0;
        while (off < in->size && rc == PG_OK) {
            size_t n = 0;
            while (n < 64 && off + n * 4096 < in->size) {
                IODMACommand::Segment64 seg = {};
                UInt64 pos = in->mem_offset + off + n * 4096;
                UInt64 end = pos + 4096;
                UInt32 count = 1;
                if (m.dma->gen64IOVMSegments(&pos, &seg, &count) != kIOReturnSuccess ||
                    count != 1 || pos != end || seg.fLength != 4096 ||
                    (seg.fIOVMAddr & 4095) || seg.fIOVMAddr >= (1ULL << 40)) {
                    rc = PG_BAD_ARGS;
                    break;
                }
                pages[n] = seg.fIOVMAddr;
                n++;
            }
            if (rc != PG_OK)
                break;
            rc = pgpu_bind_pages((uint32_t)fSpace, in->va + off, pages, n, true, in->pte_kind);
            off += n * 4096;
        }
    } else if (!m.piece) {
        rc = pgpu_bind_vram((uint32_t)fSpace, in->va, m.vram + in->mem_offset, in->size, in->pte_kind);
    } else {
        const uint64_t end = in->mem_offset + in->size;
        uint64_t at = 0; /* offset of the piece in the object */
        for (uint32_t i = 0; i < m.pieces && rc == PG_OK; at += m.piece[i++].size) {
            const uint64_t from = at > in->mem_offset ? at : in->mem_offset;
            const uint64_t to = at + m.piece[i].size < end ? at + m.piece[i].size : end;
            if (from < to)
                rc = pgpu_bind_vram((uint32_t)fSpace, in->va + (from - in->mem_offset), m.piece[i].vram + (from - at), to - from, in->pte_kind);
        }
    }
    if (rc == PG_OK)
        rc = pgpu_bind_done((uint32_t)fSpace);
    if (rc == PG_OK) {
        commitBindings(count);
    } else {
        fGPU->runtimeFailedLocked(); /* A failed chunk/flush can leave live partial PTEs. */
    }
    IOLockUnlock(fGPU->lock());
    return rc == PG_OK ? kIOReturnSuccess : kIOReturnError;
}

IOReturn PascalGPUUserClient::doUnbind(const pgpu_vm_unbind *in)
{
    uint32_t count = 0;
    IOReturn status = prepareBindings(in->va, in->size, 0, &count);
    if (status != kIOReturnSuccess)
        return status;
    if (!fGPU->lockAwake())
        return kIOReturnNotReady;
    status = checkSpaceIdle();
    if (status == kIOReturnSuccess) {
        if (pgpu_unbind((uint32_t)fSpace, in->va, in->size) == PG_OK) {
            commitBindings(count);
        } else {
            fGPU->runtimeFailedLocked();
            status = kIOReturnError;
        }
    }
    IOLockUnlock(fGPU->lock());
    return status;
}

IOReturn PascalGPUUserClient::doWait(const pgpu_wait_in *in, pgpu_wait_out *out)
{
    uint64_t deadline = 0, slice = 0;
    clock_interval_to_deadline(in->timeout_ms, kMillisecondScale, &deadline);
    nanoseconds_to_absolutetime(2000000, &slice); /* safety-net poll while sleeping on the MSI */
    bool poll = true;
    uint64_t epoch = 0;
    for (;;) {
        IOLockLock(fLock);
        if (!fGPU || fSpace < 0) {
            IOLockUnlock(fLock);
            return kIOReturnNotReady;
        }
        if (!ownsChan(in->chan) || (epoch && epoch != fChanEpoch[in->chan])) {
            IOLockUnlock(fLock);
            return kIOReturnBadArgument;
        }
        epoch = fChanEpoch[in->chan];
        const bool irq = fGPU->irqOn();
        uint64_t done = 0;
        const uint64_t gen = irq ? fGPU->irqGen() : 0;
        if (!fGPU->lockAwake()) {
            IOLockUnlock(fLock);
            return kIOReturnNotReady;
        }
        /* With MSI the interrupt handler services PFIFO; polling here too would ack
         * a non-stall interrupt meant to wake another waiter. Only poll when a sleep
         * ran out without any interrupt. */
        if (poll)
            pgpu_poll_errors();
        if (pgpu_runtime_failed()) {
            fGPU->runtimeFailedLocked();
            IOLockUnlock(fGPU->lock());
            IOLockUnlock(fLock);
            return kIOReturnNotReady;
        }
        int32_t rc = pgpu_completed(in->chan, &done);
        uint32_t err = pgpu_chan_error(in->chan);
        IOLockUnlock(fGPU->lock());
        IOLockUnlock(fLock);
        if (rc != PG_OK)
            return kIOReturnError;
        out->completed = done;
        out->pad = 0;
        if (done >= in->seq) {
            out->status = 0;
            return kIOReturnSuccess;
        }
        if (err) {
            GLOG("channel %u: killed by PFIFO error 0x%x while waiting for %llu (done %llu)", in->chan, err, in->seq, done);
            out->status = 2;
            return kIOReturnSuccess;
        }
        uint64_t now = 0;
        clock_get_uptime(&now);
        if (now >= deadline) {
            out->status = 1;
            return kIOReturnSuccess;
        }
        if (irq) {
            fGPU->sleepIrq(gen, now + slice < deadline ? now + slice : deadline);
            poll = fGPU->irqGen() == gen;
        } else {
            IOSleep(1);
        }
    }
}

IOReturn PascalGPUUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *a,
                                             IOExternalMethodDispatch *, OSObject *, void *)
{
    if (!fLock)
        return kIOReturnNotReady;
    if (selector == PGPU_SEL_WAIT) {
        if (a->structureInputSize != sizeof(pgpu_wait_in) || a->structureOutputSize != sizeof(pgpu_wait_out) ||
            !a->structureInput || !a->structureOutput)
            return kIOReturnBadArgument;
        return doWait((const pgpu_wait_in *)a->structureInput, (pgpu_wait_out *)a->structureOutput);
    }
    IOLockLock(fLock);
    IOReturn r = dispatch(selector, a);
    IOLockUnlock(fLock);
    return r;
}

IOReturn PascalGPUUserClient::dispatch(uint32_t selector, IOExternalMethodArguments *a)
{
    if (!fGPU || fSpace < 0)
        return kIOReturnNotReady;
#define IN(T) (a->structureInputSize == sizeof(T) ? (const T *)a->structureInput : nullptr)
#define OUT(T) (a->structureOutputSize == sizeof(T) ? (T *)a->structureOutput : nullptr)
    switch (selector) {
    case PGPU_SEL_INFO: {
        struct pgpu_info *o = OUT(struct pgpu_info);
        return o ? doInfo(o) : kIOReturnBadArgument;
    }
    case PGPU_SEL_MEM_NEW: {
        const pgpu_mem_new_in *i = IN(pgpu_mem_new_in);
        pgpu_mem_new_out *o = OUT(pgpu_mem_new_out);
        if (!i || !o)
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        IOReturn rc = doMemNew(i, o);
        IOLockUnlock(fGPU->lock());
        return rc;
    }
    case PGPU_SEL_MEM_IMPORT: {
        const pgpu_mem_import_in *i = IN(pgpu_mem_import_in);
        pgpu_mem_new_out *o = OUT(pgpu_mem_new_out);
        if (!i || !o)
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        IOReturn rc = doMemImport(i, o);
        IOLockUnlock(fGPU->lock());
        return rc;
    }
    case PGPU_SEL_MEM_FREE: {
        const pgpu_handle *i = IN(pgpu_handle);
        if (!i)
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        IOReturn rc = doMemFree(i->handle);
        IOLockUnlock(fGPU->lock());
        return rc;
    }
    case PGPU_SEL_VM_BIND: {
        const pgpu_vm_bind *i = IN(pgpu_vm_bind);
        return i ? doBind(i) : kIOReturnBadArgument;
    }
    case PGPU_SEL_VM_UNBIND: {
        const pgpu_vm_unbind *i = IN(pgpu_vm_unbind);
        return i ? doUnbind(i) : kIOReturnBadArgument;
    }
    case PGPU_SEL_CHAN_NEW: {
        const pgpu_chan_new_in *i = IN(pgpu_chan_new_in); /* absent before 0.9.5 */
        pgpu_chan_new_out *o = OUT(pgpu_chan_new_out);
        if (!o || (i && i->flags & ~PGPU_CHAN_COPY))
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        int32_t c = pgpu_chan_new((uint32_t)fSpace, i && i->flags & PGPU_CHAN_COPY);
        if (c < 0 && pgpu_runtime_failed())
            fGPU->runtimeFailedLocked(); /* Partial channel creation retains GPU-visible targets. */
        IOLockUnlock(fGPU->lock());
        if (c < 0)
            return kIOReturnNoResources;
        if (c >= PGPU_MAX_CHANNELS) {
            if (!fGPU->lockAwake())
                return kIOReturnNotReady;
            if (pgpu_chan_free((uint32_t)c) != PG_OK)
                fGPU->runtimeFailedLocked();
            IOLockUnlock(fGPU->lock());
            return kIOReturnNoResources;
        }
        if (++fNextChanEpoch == 0)
            ++fNextChanEpoch;
        fChanEpoch[c] = fNextChanEpoch;
        o->chan = (uint32_t)c;
        o->pad = 0;
        return kIOReturnSuccess;
    }
    case PGPU_SEL_CHAN_FREE: {
        const pgpu_handle *i = IN(pgpu_handle);
        if (!i || !ownsChan(i->handle))
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        int32_t rc = pgpu_chan_free(i->handle);
        if (rc != PG_OK)
            fGPU->runtimeFailedLocked();
        IOLockUnlock(fGPU->lock());
        if (rc != PG_OK)
            return kIOReturnError;
        fChanEpoch[i->handle] = 0;
        return kIOReturnSuccess;
    }
    case PGPU_SEL_EXEC: {
        const pgpu_exec_in *i = IN(pgpu_exec_in);
        pgpu_exec_out *o = OUT(pgpu_exec_out);
        if (!i || !o || !ownsChan(i->chan) || i->count > PGPU_EXEC_MAX)
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        int32_t rc = pgpu_exec(i->chan, (const PgExecEntry *)i->entries, i->count, &o->seq);
        if (rc != PG_OK && pgpu_runtime_failed())
            fGPU->runtimeFailedLocked();
        IOLockUnlock(fGPU->lock());
        return rc == PG_OK ? kIOReturnSuccess : kIOReturnError;
    }
    case PGPU_SEL_TIME: {
        pgpu_time_out *o = OUT(pgpu_time_out);
        if (!o)
            return kIOReturnBadArgument;
        if (!fGPU->lockAwake())
            return kIOReturnNotReady;
        o->ns = pgpu_timestamp();
        IOLockUnlock(fGPU->lock());
        return kIOReturnSuccess;
    }
    default:
        return kIOReturnUnsupported;
    }
#undef IN
#undef OUT
}

/*
 * PascalNoFramebuffer claims the GP108's IOFramebuffer match category so that the
 * generic IONDRVFramebuffer (IONameMatch "display", probe score 20000) cannot attach a
 * framebuffer to a GPU whose display engine is fused off.
 * It is independent of PascalGPU (also active with -pgpu_off).
 */
class PascalNoFramebuffer : public IOService {
    OSDeclareDefaultStructors(PascalNoFramebuffer)
public:
    bool start(IOService *provider) override;
};
OSDefineMetaClassAndStructors(PascalNoFramebuffer, IOService)

/*
 * Nothing else to do: matching is the whole job. Note for hackintosh hosts: once the
 * dGPU is powered, WhateverGreen sees an external GPU and, by default, patches
 * AppleGraphicsDevicePolicy and skips its AppleBacklight patch, which locks the
 * built-in panel brightness. Boot with agdpmod=ignore applbkl=1 to avoid that.
 */
bool PascalNoFramebuffer::start(IOService *provider)
{
    return IOService::start(provider);
}
