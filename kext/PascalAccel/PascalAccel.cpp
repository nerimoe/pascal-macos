/*
 * PascalAccel: headless IOAccelerator for the GP108 (MX250) that makes Metal.framework create an MTLDevice and load
 * NullMoth's NVMTLDriver.bundle. Derived from NullMoth's kexts/NVRM/accel/nvrm-accel.cpp (NVAccel) at db3716f:
 *
 *   NullMoth NVIDIA driver for macOS
 *   Copyright (c) 2026 NullMoth Systems.
 *   SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
 *
 * Private, noncommercial research build; NOT for upstream submission. Changes from NVAccel:
 *  - no NVRM / NVRMFB / NVKMS: no VRAM, GPU-VA, surfshare, flip, scan-out, CRC or display-pipe paths;
 *  - headless from the start: no framebuffer watching, debug.nvaccel_headless reads 1, debug.nvaccelfb reads 0;
 *  - MetalPluginName is published once the PascalGPU service on the same PCI device has registered
 *    (PascalGPU calls registerService() at the end of its bring-up), so Metal never offers a device NVK cannot open;
 *  - NVK does not come through here: nvkmd/pascal opens the PascalGPU user client directly, so the NVRM client
 *    types (0x4E56xxxx) are refused;
 *  - GPU VAs for the family's own memory maps come from a private range allocator; nothing is ever submitted through
 *    the family, so they are bookkeeping only;
 *  - start() needs boot-arg pascalaccel=1 (boot-loop guard); -pascalaccel_off overrides.
 * x86_64, one build per system: macOS 15, or macOS 26 with NM_TAHOE=1 (tahoe_fwd.h, see gen_tahoe_fwd.py).
 */

#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IORangeAllocator.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOTimerEventSource.h>
#include <pexpert/pexpert.h>
#include <libkern/OSKextLib.h>
#include <libkern/c++/OSSymbol.h>
#include <mach/kmod.h>
#include <sys/sysctl.h>
#include "IOAccelerator.h"
#include "IOGraphicsAccelerator2.h"
#include "IOAccelEventMachineFast2.h"
#include "IOAccelLegacyDisplayMachine.h"
#include "IOAccelTask.h"
#include "IOAccelMemoryMap.h"
#include "IOAccelResource2.h"
#include "IOAccelSysMemory.h"
#include "IOAccelVidMemory.h"
#include "IOAccelLegacySurface.h"
#include "IOAccelLegacyDisplayPipe.h"
#include "IOAccelGLContext2.h"
#include "IOAccel2DContext2.h"
#include "IOAccelCLContext2.h"
#include "IOAccelVideoContext2.h"
#include "tahoe_fwd.h"   // macOS 26: inherited slots Apple no longer exports, forwarded through its vtables

#define PA_LOG_TAG "PascalAccel: "
#define ALOG(fmt, ...) do { kprintf(PA_LOG_TAG fmt "\n", ##__VA_ARGS__); IOLog(PA_LOG_TAG fmt "\n", ##__VA_ARGS__); } while (0)
#define ALOG_N(counter, max, fmt, ...) do { if ((counter) < (max)) { (counter)++; ALOG(fmt, ##__VA_ARGS__); } } while (0)

extern "C" kern_return_t _start(kmod_info_t *ki, void *d);
extern "C" kern_return_t _stop(kmod_info_t *ki, void *d);
extern "C" { KMOD_EXPLICIT_DECL(dev.pascalmetal.PascalAccel, "0.1.0", _start, _stop) }
extern "C" kern_return_t _start(kmod_info_t *, void *) { return KERN_SUCCESS; }
extern "C" kern_return_t _stop(kmod_info_t *, void *) { return KERN_SUCCESS; }

/* ---- sysctls the plugin reads (NVMTLDevice.m:175-180, 319-325; nvmtl_vk.c:1835) ------------------------------- */
// debug.nvaccel_headless = 1: WindowServer never gets this device (it composites on the VM's display GPU).
// debug.nvaccelfb = 0: allow-list entries marked '!' (armed-only) are refused. Both read-only here.
static int gHeadless = 1;
static int gArmed = 0;
SYSCTL_INT(_debug, OID_AUTO, nvaccel_headless, CTLFLAG_RD | CTLFLAG_LOCKED | CTLFLAG_KERN, &gHeadless, 0,
           "1 = headless NVIDIA Metal device (PascalAccel): apps only, never WindowServer");
SYSCTL_INT(_debug, OID_AUTO, nvaccelfb, CTLFLAG_RD | CTLFLAG_LOCKED | CTLFLAG_KERN, &gArmed, 0,
           "0 = no display pipe on this accelerator (PascalAccel is headless)");
static bool gSysctlInstalled = false;

/* ---- private GPU-VA bookkeeping for the family's memory maps ------------------------------------------------- */
// The family asks the task for a GPU address for each IOAccelMemoryMap it creates (shared-memory, fence and resource
// maps that MTLIOAccelDevice sets up). Nothing reaches the GPU through these: NVMTLDriver does all GPU work through
// NVK -> PascalGPU. A unique, aligned, non-zero address is all the family needs.
#define PA_VA_BASE  0x0000010000000000ull   /* 1 TiB: above anything a test would confuse with a real NVK VA */
#define PA_VA_SPAN  0x0000004000000000ull   /* 256 GiB of bookkeeping space */
static IORangeAllocator *gVa;
static unsigned gVaLogs;
// pascalaccel_va=0: answer 0 like NullMoth's headless NVAccel, whose VA path needs NVRMFB (nvrm-accel.cpp:1187-1223)
static uint32_t gFakeVa = 1;

class PascalMemoryMap;

class PascalEventMachine : public IOAccelEventMachineFast2 {
    OSDeclareDefaultStructors(PascalEventMachine)
public:
    NM_TAHOE_FWD(PascalEventMachine)
    void writeStamp(int s, vendevtCommandRec *r, unsigned int v) APPLE_KEXT_OVERRIDE;
    void prepareBarrier(vendevtBarrierRec *) APPLE_KEXT_OVERRIDE {}
    void completeBarrier(vendevtBarrierRec *) APPLE_KEXT_OVERRIDE {}
    void writeBarrierElement(vendevtBarrierRec *, int, unsigned int) APPLE_KEXT_OVERRIDE {}
    bool checkGPUProgress() APPLE_KEXT_OVERRIDE { return true; }
    bool checkChannelProgress(int) APPLE_KEXT_OVERRIDE { return true; }
    void *eventTimeout(int stamp) APPLE_KEXT_OVERRIDE { ALOG("EM eventTimeout(%d) ignored (no family channels)", stamp); return nullptr; }
};
OSDefineMetaClassAndStructors(PascalEventMachine, IOAccelEventMachineFast2)

class PascalDisplayMachine : public IOAccelLegacyDisplayMachine {
    OSDeclareDefaultStructors(PascalDisplayMachine)
public:
    NM_TAHOE_FWD(PascalDisplayMachine)
    bool displayModeWillChange() APPLE_KEXT_OVERRIDE { return true; }
    bool displayModeDidChange() APPLE_KEXT_OVERRIDE { return true; }
};
OSDefineMetaClassAndStructors(PascalDisplayMachine, IOAccelLegacyDisplayMachine)

class PascalMemoryMap : public IOAccelMemoryMap {
    OSDeclareDefaultStructors(PascalMemoryMap)
public:
    NM_TAHOE_FWD(PascalMemoryMap)
    unsigned long long fVa = 0, fVaLen = 0;
    bool fMapped = false;
    bool commitIntoGPUPageTable() APPLE_KEXT_OVERRIDE { fMapped = true; return true; }
    void releaseFromGPUPageTable() APPLE_KEXT_OVERRIDE { fMapped = false; }
    bool updateGPUPageTable() APPLE_KEXT_OVERRIDE { return fMapped; }
};
OSDefineMetaClassAndStructors(PascalMemoryMap, IOAccelMemoryMap)

class PascalTask : public IOAccelTask {
    OSDeclareDefaultStructors(PascalTask)
public:
    NM_TAHOE_FWD(PascalTask)
    unsigned long long allocate(const IOAccelMemoryMap *cmap) APPLE_KEXT_OVERRIDE {
        PascalMemoryMap *map = OSDynamicCast(PascalMemoryMap, (OSObject *)cmap);
        if (!map || !gVa || !gFakeVa) return 0;
        if (map->fVa) return map->fVa;
        unsigned long long len = map->getLength();
        // alignment the family stored in the map (offset from NullMoth's NVTask::allocate, nvrm-accel.cpp:131)
        unsigned long long align = *(const volatile unsigned long long *)((const unsigned char *)cmap + 0x80);
        if (align < 4096 || (align & (align - 1)) || align > (1ull << 30)) align = 65536;
        len = (len + 4095) & ~4095ull;
        if (!len) return 0;
        IORangeScalar va = 0;
        if (!gVa->allocate(len, &va, align)) { ALOG_N(gVaLogs, 16, "VA bookkeeping: %llu bytes refused (space full?)", len); return 0; }
        map->fVa = PA_VA_BASE + va; map->fVaLen = len;
        return map->fVa;
    }
    void deallocate(const IOAccelMemoryMap *cmap, unsigned long long) APPLE_KEXT_OVERRIDE {
        PascalMemoryMap *map = OSDynamicCast(PascalMemoryMap, (OSObject *)cmap);
        if (!map || !map->fVa || !gVa) return;
        gVa->deallocate(map->fVa - PA_VA_BASE, map->fVaLen);
        map->fVa = map->fVaLen = 0; map->fMapped = false;
    }
};
OSDefineMetaClassAndStructors(PascalTask, IOAccelTask)

/* ---- the family's vendor objects: pure virtuals closed, nothing backed by VRAM ------------------------------- */
class PascalResource : public IOAccelResource2 {
    OSDeclareDefaultStructors(PascalResource)
public:
    NM_TAHOE_FWD(PascalResource)
    void rebuildPagingBuffer() APPLE_KEXT_OVERRIDE {}
    // same arithmetic as NullMoth's NVResource (offsets read from IOAccelResource2's ivars)
    uint64_t getLevelOffset(unsigned char a0, unsigned char a1, int *a2) APPLE_KEXT_OVERRIDE {
        const unsigned char *r = (const unsigned char *)this;
        if (a2) {
            unsigned long long pitch = *(const volatile unsigned long long *)(r + 0xb8);
            unsigned base = r[0xae];
            *a2 = (int)(pitch >> ((a1 >= base) ? (unsigned)(a1 - base) : 0u));
        }
        return (unsigned long long)a0 * *(const volatile unsigned long long *)(r + 0xd0);
    }
    uint64_t getBackingLevelOffset(unsigned char a0, unsigned char a1, int *a2) APPLE_KEXT_OVERRIDE {
        const unsigned char *r = (const unsigned char *)this;
        if (a2) {
            unsigned long long pitch = *(const volatile unsigned long long *)(r + 0xc0);
            unsigned base = r[0xae];
            *a2 = (int)(pitch >> ((a1 >= base) ? (unsigned)(a1 - base) : 0u));
        }
        return (unsigned long long)a0 * *(const volatile unsigned long long *)(r + 0xd0);
    }
    uint64_t calculateIOSurfaceDeviceCacheVRAMBytes(unsigned long long *a0, unsigned long long *a1) APPLE_KEXT_OVERRIDE {
        unsigned long long size = *(const volatile unsigned long long *)((const unsigned char *)this + 0xd0);
        if (a1) *a1 = 1;
        if (a0) *a0 = size;
        return size;
    }
    bool addToAperture() APPLE_KEXT_OVERRIDE { return false; }
    void removeFromAperture() APPLE_KEXT_OVERRIDE {}
    void *getApertureMemoryDescriptor(unsigned long long *a0) APPLE_KEXT_OVERRIDE { if (a0) *a0 = 0; return nullptr; }
};
OSDefineMetaClassAndStructors(PascalResource, IOAccelResource2)

class PascalSysMemory : public IOAccelSysMemory {
    OSDeclareDefaultStructors(PascalSysMemory)
    NM_TAHOE_FWD(PascalSysMemory)
};
OSDefineMetaClassAndStructors(PascalSysMemory, IOAccelSysMemory)

static unsigned gVmLogs;
class PascalVidMemory : public IOAccelVidMemory {
    OSDeclareDefaultStructors(PascalVidMemory)
public:
    NM_TAHOE_FWD(PascalVidMemory)
    // No VRAM through the family: NVK allocates VRAM from PascalGPU. The family treats false as "not resident".
    bool allocPhysical() APPLE_KEXT_OVERRIDE {
        ALOG_N(gVmLogs, 8, "PascalVidMemory::allocPhysical(%p): no VRAM through the accelerator (NVK owns VRAM) -> false", this);
        return false;
    }
    void deallocPhysical() APPLE_KEXT_OVERRIDE {}
    uint64_t getPhysicalSegment(unsigned long long, unsigned long long *a1) APPLE_KEXT_OVERRIDE { if (a1) *a1 = 0; return 0; }
};
OSDefineMetaClassAndStructors(PascalVidMemory, IOAccelVidMemory)

class PascalSurface : public IOAccelLegacySurface {
    OSDeclareDefaultStructors(PascalSurface)
public:
    NM_TAHOE_FWD(PascalSurface)
    void setSyncCommand(unsigned int *, unsigned int &, unsigned int &, _AMDSurfaceSwapSyncOptions const &) const APPLE_KEXT_OVERRIDE {}
    void _pure335() APPLE_KEXT_OVERRIDE {}
    bool copyFromBuffer(int, int, int, int, unsigned int, unsigned int, IOAccelEvent *, IOAccelResource2 *, IOAccelSysMemory *,
                        unsigned int, unsigned long long, unsigned int) APPLE_KEXT_OVERRIDE { return false; }
    bool copyToBuffer(int, int, int, int, unsigned int, unsigned int, IOAccelEvent *, IOAccelResource2 *, IOAccelSysMemory *,
                      unsigned int, unsigned long long, unsigned int) APPLE_KEXT_OVERRIDE { return false; }
    void submitSwapCopy(IOAccelEvent *, IOAccelResource2 *, IOAccelResource2 *) APPLE_KEXT_OVERRIDE {}
    // NullMoth's NVSurface::shapeSurface, without its logging: shape each present buffer as a linear surface
    void shapeSurface(unsigned int a0, unsigned short a1, unsigned short a2) APPLE_KEXT_OVERRIDE {
        const unsigned w = a1, h = a2;
        uint32_t smode = *(const volatile uint32_t *)((const uint8_t *)this + 0x11B0);
        unsigned bpp = ((smode >> 16) & 0xf) + 1;
        if (bpp < 4 || bpp > 16) bpp = 4;
        unsigned pitch = (unsigned)((w * bpp + 255u) & ~255u);
        unsigned size = pitch * h;
        IOAccelResource2 **bufs = (IOAccelResource2 **)((uint8_t *)this + 0x11C0);
        for (unsigned i = 0; i < 32; i++) {
            if (!(a0 & (1u << i))) continue;
            IOAccelResource2 *r = OSDynamicCast(IOAccelResource2, bufs[i]);
            if (r) r->initSurfaceBuffer(this, w, h, size, pitch, 0);
        }
    }
    uint32_t getDirtyBufferBitsFromPrivateModeBits(unsigned long long) APPLE_KEXT_OVERRIDE { return 0; }
};
OSDefineMetaClassAndStructors(PascalSurface, IOAccelLegacySurface)

class PascalDisplayPipe : public IOAccelLegacyDisplayPipe {
    OSDeclareDefaultStructors(PascalDisplayPipe)
    NM_TAHOE_FWD(PascalDisplayPipe)
};
OSDefineMetaClassAndStructors(PascalDisplayPipe, IOAccelLegacyDisplayPipe)

class PascalGLContext : public IOAccelGLContext2 {
    OSDeclareDefaultStructors(PascalGLContext)
public:
    NM_TAHOE_FWD(PascalGLContext)
    void _pure362() APPLE_KEXT_OVERRIDE {}
    void _pure363() APPLE_KEXT_OVERRIDE {}
    void _pure364() APPLE_KEXT_OVERRIDE {}
    void _pure367() APPLE_KEXT_OVERRIDE {}
};
OSDefineMetaClassAndStructors(PascalGLContext, IOAccelGLContext2)

class Pascal2DContext : public IOAccel2DContext2 {
    OSDeclareDefaultStructors(Pascal2DContext)
public:
    NM_TAHOE_FWD(Pascal2DContext)
    void _pure362() APPLE_KEXT_OVERRIDE {}
    void _pure363() APPLE_KEXT_OVERRIDE {}
};
OSDefineMetaClassAndStructors(Pascal2DContext, IOAccel2DContext2)

class PascalCLContext : public IOAccelCLContext2 {
    OSDeclareDefaultStructors(PascalCLContext)
    NM_TAHOE_FWD(PascalCLContext)
};
OSDefineMetaClassAndStructors(PascalCLContext, IOAccelCLContext2)

class PascalVideoContext : public IOAccelVideoContext2 {
    OSDeclareDefaultStructors(PascalVideoContext)
    NM_TAHOE_FWD(PascalVideoContext)
};
OSDefineMetaClassAndStructors(PascalVideoContext, IOAccelVideoContext2)

/* ---- the accelerator ------------------------------------------------------------------------------------------ */
#define PA_STAMP_BYTES 16384u
class PascalAccel : public IOGraphicsAccelerator2 {
    OSDeclareDefaultStructors(PascalAccel)
public:
    NM_TAHOE_FWD(PascalAccel)
    static PascalAccel *gAccel;
    IOBufferMemoryDescriptor *fStamps = nullptr;
    IORangeAllocator *fRanges[32] = {};
    IOPCIDevice *fPCI = nullptr;
    OSObject *fMetalPlugin = nullptr;      // withheld MetalPluginName until PascalGPU publishes
    IONotifier *fGpuNote = nullptr;
    IOLock *fLock = nullptr;
    unsigned fUcLogged = 0;
    IOWorkLoop *fStatsWL = nullptr;
    IOTimerEventSource *fStatsTimer = nullptr;

    // Activity Monitor's GPU History reads "Device Utilization %" from PerformanceStatistics. No work passes through
    // the family, so it never fills that in; copy PascalGPU's busy share (PascalGPUUtilization) once a second.
    void updateStats(IOTimerEventSource *src) {
        unsigned pct = 0;
        if (IOService *gpu = pascalGPU())
            if (OSNumber *n = OSDynamicCast(OSNumber, gpu->getProperty("PascalGPUUtilization"))) pct = n->unsigned32BitValue();
        OSDictionary *old = OSDynamicCast(OSDictionary, getProperty("PerformanceStatistics"));
        OSDictionary *d = old ? OSDictionary::withDictionary(old) : OSDictionary::withCapacity(4);
        if (d) {
            static const char *const keys[] = { "Device Utilization %", "Device Unit 0 Utilization %",
                                                "Device Utilization % at cur p-state" };
            for (const char *k : keys)
                if (OSNumber *v = OSNumber::withNumber(pct, 32)) { d->setObject(k, v); v->release(); }
            setProperty("PerformanceStatistics", d);
            d->release();
        }
        src->setTimeoutMS(1000);
    }

    uint64_t getStampMemory(unsigned int *p) APPLE_KEXT_OVERRIDE {
        if (!fStamps) {
            fStamps = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task, kIODirectionInOut | kIOMemoryPhysicallyContiguous,
                                                                  PA_STAMP_BYTES, 4096);
            if (fStamps) { fStamps->prepare(); bzero(fStamps->getBytesNoCopy(), PA_STAMP_BYTES); }
        }
        if (p) *p = fStamps ? PA_STAMP_BYTES / 4 : 0;
        return (uint64_t)fStamps;
    }
    OSObject *newEventMachine() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalEventMachine); }
    OSObject *newGPUTask(const char *who) {
        for (unsigned i = 0; i < 32; i++) if (!fRanges[i]) {
            fRanges[i] = IORangeAllocator::withRange(1ULL << 40, 4096);
            if (fRanges[i]) fRanges[i]->allocateRange(0, 0x100000);
        }
        PascalTask *t = OSTypeAlloc(PascalTask);
        bool ok = t && t->init(this, 1, fRanges);
        if (t && !ok) { ALOG("%s: IOAccelTask::init failed", who); t->release(); t = nullptr; }
        return t;
    }
    OSObject *createUserGPUTask() APPLE_KEXT_OVERRIDE { return newGPUTask("createUserGPUTask"); }
    OSObject *createKernelGPUTask() APPLE_KEXT_OVERRIDE { return newGPUTask("createKernelGPUTask"); }
    // NullMoth's tested values (nvrm-accel.cpp:198-226) with one display slot; offsets are IOAccelConfig ivars.
    void populateAccelConfig(IOAccelConfig *c) APPLE_KEXT_OVERRIDE {
        uint8_t *p = reinterpret_cast<uint8_t *>(c);
        if (!p || ((uintptr_t)p & 0xFFF) + 0x70 > 0x1000) { ALOG("populateAccelConfig(%p): refusing to write", p); return; }
        *(uint64_t *)(p + 0x00) = (uint64_t)(uintptr_t)"NVIDIAAccelerator";
        *(uint32_t *)(p + 0x08) = 0x30844300u;
        *(uint32_t *)(p + 0x0c) = 15u;
        *(uint32_t *)(p + 0x18) = 8u;
        *(uint32_t *)(p + 0x28) = 5u;   // NullMoth kNvMaxFB; kept at the tested value
        *(uint32_t *)(p + 0x30) = 0x40004000u;
        *(uint32_t *)(p + 0x34) = 0x00008000u;
        *(uint32_t *)(p + 0x38) = 0x00008000u;
        *(uint8_t  *)(p + 0x44) = 0;
        *(uint8_t  *)(p + 0x46) = 1;
        *(uint8_t  *)(p + 0x47) = 1;
        *(uint64_t *)(p + 0x48) = 0x0000001F0000000FULL;
        *(uint64_t *)(p + 0x50) = 0x7FFFFFFF0000001FULL;
        *(uint64_t *)(p + 0x58) = 0x0000000C00000000ULL;
        *(uint32_t *)(p + 0x64) = 0x4Bu;
    }
    bool configureDevice(IOPCIDevice *) APPLE_KEXT_OVERRIDE { return true; }   // PascalGPU owns the hardware
    void teardownDevice(IOPCIDevice *) APPLE_KEXT_OVERRIDE {}
    OSObject *newDisplayPipe() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalDisplayPipe); }
    OSObject *newDisplayMachine() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalDisplayMachine); }
    OSObject *newGLContext() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalGLContext); }
    OSObject *newCLContext() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalCLContext); }
    OSObject *newSurface() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalSurface); }
    OSObject *new2DContext() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(Pascal2DContext); }
    OSObject *newVideoContext() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalVideoContext); }
    OSObject *newSysMemory() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalSysMemory); }
    OSObject *newVidMemory() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalVidMemory); }
    OSObject *newResource() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalResource); }
    OSObject *newMemoryMap() APPLE_KEXT_OVERRIDE { return OSTypeAlloc(PascalMemoryMap); }

    // The PascalGPU service on our PCI device (PascalGPU and PascalAccel are both clients of the IOPCIDevice).
    IOService *pascalGPU() {
        if (!fPCI) return nullptr;
        IOService *found = nullptr;
        if (OSIterator *it = fPCI->getClientIterator()) {
            while (OSObject *o = it->getNextObject()) {
                IOService *s = OSDynamicCast(IOService, o);
                if (s && !strcmp(s->getMetaClass()->getClassName(), "PascalGPU")) { found = s; break; }
            }
            it->release();
        }
        return found;
    }

    IOReturn newUserClient(task_t owningTask, void *securityID, UInt32 type, IOUserClient **handler) APPLE_KEXT_OVERRIDE {
        if ((type & 0xFFFF0000u) == 0x4E560000u) {   // NullMoth NVK's NVRM client types: our NVK opens PascalGPU instead
            ALOG_N(fUcLogged, 40, "newUserClient(0x%x): NVRM client type -- refused (open PascalGPU for NVK)", (unsigned)type);
            return kIOReturnUnsupported;
        }
        if (type == 0x50475055u) {
            // NVK's PascalGPU client ('PGPU'), made and attached here: app sandboxes (WebKit's GPU process, App Store
            // apps) allow user clients whose provider is an IOAccelerator, not ones on PascalGPU itself. The client
            // finds the PascalGPU next to us on the PCI device.
            IOReturn r = kIOReturnNotReady;
            IOUserClient *uc = pascalGPU() ? OSDynamicCast(IOUserClient, OSMetaClass::allocClassWithName("PascalGPUUserClient")) : nullptr;
            if (uc && uc->initWithTask(owningTask, securityID, type, nullptr) && uc->attach(this)) {
                if (uc->start(this)) {
                    *handler = uc;
                    r = kIOReturnSuccess;
                } else {
                    uc->detach(this);
                }
            }
            if (r != kIOReturnSuccess && uc) uc->release();
            ALOG_N(fUcLogged, 40, "newUserClient('PGPU') -> 0x%x", (unsigned)r);
            return r;
        }
        IOReturn r = IOGraphicsAccelerator2::newUserClient(owningTask, securityID, type, handler);
        ALOG_N(fUcLogged, 40, "newUserClient(type %u) -> 0x%x %s", (unsigned)type, (unsigned)r,
               (handler && *handler) ? (*handler)->getMetaClass()->getClassName() : "(none)");
        return r;
    }

    // MetalPluginName goes on once a PascalGPU service has published on our PCI device.
    void publishPluginLocked(IOService *gpu, const char *why) {
        if (!fMetalPlugin || getProperty("MetalPluginName")) return;
        setProperty("MetalPluginName", fMetalPlugin);
        setProperty("PascalAccelPluginPublished", why);
        ALOG("MetalPluginName published (%s, %s): new Metal processes get the NVMTLDriver device",
             why, gpu ? gpu->getName() : "?");
    }
    static bool gpuPublished(void *target, void *, IOService *svc, IONotifier *) {
        PascalAccel *me = (PascalAccel *)target;
        if (!me || !svc || svc->getProvider() != me->fPCI) return true;   // another GPU's PascalGPU: not ours
        if (me->fLock) IOLockLock(me->fLock);
        me->publishPluginLocked(svc, "PascalGPU published");
        if (me->fLock) IOLockUnlock(me->fLock);
        return true;
    }

    IOService *probe(IOService *provider, SInt32 *score) APPLE_KEXT_OVERRIDE {
        IOPCIDevice *pci = OSDynamicCast(IOPCIDevice, provider);
        if (!pci) return nullptr;
        const unsigned ven = pci->configRead16(0x00), dev = pci->configRead16(0x02), cls = pci->configRead8(0x0B);
        if (ven != 0x10de || dev != 0x1d13 || cls != 0x03) {
            ALOG("probe: %04x:%04x class %02x is not the GP108 we drive -- not claiming", ven, dev, cls);
            return nullptr;
        }
        return IOGraphicsAccelerator2::probe(provider, score);
    }
    bool start(IOService *provider) APPLE_KEXT_OVERRIDE {
        uint32_t gate = 0; char off[4];
        if (PE_parse_boot_argn("-pascalaccel_off", off, sizeof off)) { ALOG("-pascalaccel_off: not starting"); return false; }
        if (!PE_parse_boot_argn("pascalaccel", &gate, sizeof gate) || !gate) { ALOG("boot-arg pascalaccel=1 absent: not starting"); return false; }
        fPCI = OSDynamicCast(IOPCIDevice, provider);
        if (!fPCI) return false;
        fLock = IOLockAlloc();
        { uint32_t v = 1; if (PE_parse_boot_argn("pascalaccel_va", &v, sizeof v)) gFakeVa = v; }
        if (!gVa) {
            gVa = IORangeAllocator::withRange(PA_VA_SPAN, 65536, 0, IORangeAllocator::kLocking);
            if (gVa) gVa->allocateRange(0, 0x100000);   // never hand out offset 0
        }
        // Withhold the personality's MetalPluginName until PascalGPU is up (re-published by gpuPublished()).
        if (OSObject *mp = getProperty("MetalPluginName")) { mp->retain(); fMetalPlugin = mp; removeProperty("MetalPluginName"); }

        ALOG("start(%s): IOGraphicsAccelerator2::start", provider->getName());
        if (!IOGraphicsAccelerator2::start(provider)) { ALOG("IOGraphicsAccelerator2::start failed"); return false; }
        gAccel = this;
        // IOAccelSharedUserClient2::new_resource sleeps in acceleratorWaitEnabled() until this runs (NullMoth's note,
        // re/IOGraphicsAccelerator2.h:140-147); with no display machine mode change it is never called otherwise.
        enableAccelerator();
        setProperty("NVAccelHeadless", kOSBooleanTrue);   // the property NullMoth's headless mode sets
        setProperty("PascalAccelHeadless", kOSBooleanTrue);
        if (!gSysctlInstalled) {
            sysctl_register_oid(&sysctl__debug_nvaccel_headless);
            sysctl_register_oid(&sysctl__debug_nvaccelfb);
            gSysctlInstalled = true;
        }
        if (OSDictionary *m = serviceMatching("PascalGPU")) {
            fGpuNote = addMatchingNotification(gIOPublishNotification, m, &PascalAccel::gpuPublished, this, nullptr, 0);
            m->release();   // existing PascalGPU services are delivered immediately by addMatchingNotification
        }
        uint32_t nowait = 0;
        if (PE_parse_boot_argn("pascalaccel_nowait", &nowait, sizeof nowait) && nowait) {
            if (fLock) IOLockLock(fLock);
            publishPluginLocked(nullptr, "pascalaccel_nowait=1");
            if (fLock) IOLockUnlock(fLock);
        }
        fStatsWL = IOWorkLoop::workLoop();
        if (fStatsWL) {
            fStatsTimer = IOTimerEventSource::timerEventSource(
                this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &PascalAccel::updateStats));
            if (fStatsTimer && fStatsWL->addEventSource(fStatsTimer) == kIOReturnSuccess) fStatsTimer->setTimeoutMS(1000);
            else { OSSafeReleaseNULL(fStatsTimer); ALOG("utilization timer failed: Activity Monitor shows no load"); }
        }
        if (!fGpuNote) ALOG("could not watch for PascalGPU: MetalPluginName stays withheld (boot with pascalaccel_nowait=1)");
        registerService();
        ALOG("up: headless accelerator on %04x:%04x, plugin name %s", fPCI->configRead16(0), fPCI->configRead16(2),
             getProperty("MetalPluginName") ? "published" : "withheld until PascalGPU publishes");
        return true;
    }
    void stop(IOService *provider) APPLE_KEXT_OVERRIDE {
        ALOG("stop");
        if (fGpuNote) { fGpuNote->remove(); fGpuNote = nullptr; }
        if (fStatsTimer) {
            fStatsTimer->cancelTimeout();
            if (fStatsWL) fStatsWL->removeEventSource(fStatsTimer);
            OSSafeReleaseNULL(fStatsTimer);
        }
        OSSafeReleaseNULL(fStatsWL);
        if (gSysctlInstalled) {
            sysctl_unregister_oid(&sysctl__debug_nvaccel_headless);
            sysctl_unregister_oid(&sysctl__debug_nvaccelfb);
            gSysctlInstalled = false;
        }
        if (gAccel == this) gAccel = nullptr;
        IOGraphicsAccelerator2::stop(provider);
    }
    void free() APPLE_KEXT_OVERRIDE {
        if (fMetalPlugin) { fMetalPlugin->release(); fMetalPlugin = nullptr; }
        if (fLock) { IOLockFree(fLock); fLock = nullptr; }
        // fStamps / fRanges stay alive with the family objects that may still point at them; an accelerator is not
        // expected to be freed before the kext is unloaded at shutdown.
        IOGraphicsAccelerator2::free();
    }
};
OSDefineMetaClassAndStructors(PascalAccel, IOGraphicsAccelerator2)
PascalAccel *PascalAccel::gAccel = nullptr;

void PascalEventMachine::writeStamp(int s, vendevtCommandRec *, unsigned int v)
{
    PascalAccel *a = PascalAccel::gAccel;
    if (!a || !a->fStamps || s < 0 || s >= (int)(PA_STAMP_BYTES / 4)) return;
    volatile unsigned int *base = (volatile unsigned int *)a->fStamps->getBytesNoCopy();
    if (base) base[s] = v;
}

NM_TAHOE_FWD_DEFS
