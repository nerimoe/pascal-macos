"""Run actual start/teardown/free methods against failed-start resource accounting.
Usage (macOS/Xcode): python3 tests/driver/test_client_start_cleanup.py REPO OUTPUT
CPU model only; no driver is loaded.
"""
from pathlib import Path
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
source = (root / "kext/PascalGPU/PascalGPU.cpp").read_text()
methods = source[source.index("bool PascalGPUUserClient::start(IOService *provider)"):
                 source.index("IOReturn PascalGPUUserClient::clientMemoryForType(")]
a = source.index("void PascalGPUUserClient::freeBindings(")
b = source.index("{", a); e = b + 1; depth = 1
while depth:
    depth += (source[e] == "{") - (source[e] == "}"); e += 1
methods += "\n" + source[a:e]
memory = source[source.index("struct PgMem {"):source.index("class PascalGPUUserClient :")]
harness = r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <strings.h>
#include "pascal_gpu_uapi.h"
#include "pascal_gpu_ffi.h"
using IOLock = std::mutex;
using IOReturn = int;
constexpr IOReturn kIOReturnSuccess = 0;
void traceClientExit(const void *, const char *) {}
bool failLock, failMem, superOK;
int locks, arrays, baseFrees, spacesFreed, runtimeFailures, completes, mdReleases, clears, dmaReleases, vramFrees;
bool failSpaceFree, fatalSpace;
IOLock *IOLockAlloc() { if (failLock) return nullptr; ++locks; return new IOLock; }
void IOLockFree(IOLock *p) { assert(p->try_lock()); p->unlock(); --locks; delete p; }
void IOLockLock(IOLock *p) { p->lock(); }
void IOLockUnlock(IOLock *p) { p->unlock(); }
void *IOMallocZero(size_t n) { if (failMem) return nullptr; ++arrays; return std::calloc(1, n); }
void IOFree(void *p, size_t) { assert(p); --arrays; std::free(p); }
struct IOBufferMemoryDescriptor { int complete() {++completes;return kIOReturnSuccess;} void release() {++mdReleases;} };
using IOMemoryDescriptor = IOBufferMemoryDescriptor;
struct IODMACommand { int clearMemoryDescriptor() {++clears;return kIOReturnSuccess;} void release() {++dmaReleases;} };
struct IOService { bool inactive = false; bool isInactive() { return inactive; } void terminate() { inactive = true; } };
struct IOUserClient : IOService { bool start(IOService *) { return superOK; } void free() { ++baseFrees; } };
struct PascalGPU {
    bool readyFlag = true, awake = true;
    int references = 1;
    IOLock mutex;
    void retain() { ++references; }
    void release() { --references; }
    bool ready() { return readyFlag; }
    void runtimeFailedLocked() { ++runtimeFailures; awake=false;readyFlag=false; }
    bool lockAwake() { if (!awake) return false; mutex.lock(); return true; }
    IOLock *lock() { return &mutex; }
};
PascalGPU *providerGPU;
PascalGPU *pascalGPUFor(IOService *) { return providerGPU; }
int newSpace;
int pgpu_space_new() { return newSpace; }
bool pgpu_runtime_failed() { return fatalSpace; }
int pgpu_space_free(uint32_t) { ++spacesFreed; return failSpaceFree ? -1 : PG_OK; }
void pgpu_vram_free(uint64_t, uint64_t, uint64_t) {++vramFrees;}
MEMORY
class PascalGPUUserClient : public IOUserClient {
public:
    PascalGPU *fGPU = nullptr;
    int32_t fSpace = -1;
    PgMem *fMem = nullptr;
    PgBinding *fBindings = nullptr, *fBindingsNext = nullptr; uint32_t fBindingCount = 0, fBindingCap = 0;
    uint64_t fChanEpoch[PGPU_MAX_CHANNELS] = {};
    IOLock *fLock = nullptr;
    bool start(IOService *);
    void freeBindings();
    void teardown();
    void free();
    IOReturn clientClose();
};
METHODS
int main() {
    setvbuf(stdout, nullptr, _IONBF, 0);
    for (int mode = 0; mode < 11; ++mode) {
        PascalGPU gpu;
        IOService provider;
        PascalGPUUserClient client;
        failLock = failMem = failSpaceFree = fatalSpace = false; superOK = true;
        locks = arrays = baseFrees = spacesFreed = runtimeFailures = 0;
        providerGPU = &gpu; newSpace = 3;
        if (mode == 0) providerGPU = nullptr;
        if (mode == 1) gpu.readyFlag = false;
        if (mode == 2) superOK = false;
        if (mode == 3) failLock = true;
        if (mode == 4) failMem = true;
        if (mode == 5) gpu.awake = false;
        if (mode == 6) newSpace = -1;
        if (mode == 10) { newSpace = -1; fatalSpace = true; }
        bool started = client.start(&provider);
        assert(started == (mode >= 7 && mode <= 9));
        assert(runtimeFailures == (mode == 10 ? 1 : 0));
        if (mode >= 8 && mode <= 9) {
            assert(client.clientClose() == kIOReturnSuccess);
            if (mode == 9) assert(client.clientClose() == kIOReturnSuccess);
        }
        client.free();
        printf("mode=%d started=%d arrays=%d locks=%d gpu_refs=%d spaces_freed=%d\n",
               mode, started, arrays, locks, gpu.references, spacesFreed);
        assert(arrays == 0 && locks == 0 && gpu.references == 1 && baseFrees == 1);
        assert(spacesFreed == (mode >= 7 && mode <= 9 ? 1 : 0));
        assert(gpu.mutex.try_lock()); gpu.mutex.unlock();
    }
    for(int mode=0;mode<3;++mode) {
        PascalGPU gpu; IOService provider; PascalGPUUserClient client;
        failLock=failMem=failSpaceFree=fatalSpace=false;superOK=true;newSpace=3;providerGPU=&gpu;
        locks=arrays=baseFrees=spacesFreed=runtimeFailures=0;
        assert(client.start(&provider));
        PgMem *quarantined=client.fMem;
        IOBufferMemoryDescriptor md; IODMACommand dma;
        client.fMem[1].md=&md;client.fMem[1].dma=&dma;
        client.fMem[2].size=4096;client.fMem[2].align=4096;
        completes=mdReleases=clears=dmaReleases=vramFrees=0;
        if(mode==0)gpu.awake=false;else failSpaceFree=true;
        assert(client.clientClose()==kIOReturnSuccess);
        assert(client.fSpace==-1 && !client.fMem);
        assert(arrays==1 && runtimeFailures==(mode==0?0:1));
        assert(spacesFreed==(mode==0?0:1));
        if(mode==2)assert(client.clientClose()==kIOReturnSuccess);
        client.free();
        assert(arrays==1 && locks==0 && gpu.references==1 && baseFrees==1);
        assert(!completes && !mdReleases && !clears && !dmaReleases && !vramFrees);
        // Model-only cold restart: the real driver deliberately retains this table.
        IOFree(quarantined,sizeof(PgMem)*kMaxMem);
        assert(arrays==0);
    }
    puts("PASS 14 actual client lifecycle cases: balanced normal cleanup; fatal VMM creation blocks runtime; offline/failed/duplicate-close quarantine retains backing table");
}
'''.replace("MEMORY", memory).replace("METHODS", methods)
(output / "client.cpp").write_text(harness)
subprocess.run(["xcrun", "clang++", "-std=c++20", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                "-fsanitize=address,undefined", "-pthread", "-I" + str(root / "include"), "-I", str(root / "rust/pascal-gpu-ffi/include"),
                str(output / "client.cpp"), "-o", str(output / "client")], check=True)
result = subprocess.run([str(output / "client")], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
(output / "run.txt").write_text(result.stdout)
print(result.stdout, end="")
result.check_returncode()
old = harness.replace('    if (fSpace < 0 && pgpu_runtime_failed())\n'
                      '        fGPU->runtimeFailedLocked(); /* Partial VMM creation retains its page tables. */\n', '')
assert old != harness
(output / 'missing-latch.cpp').write_text(old)
subprocess.run(["xcrun", "clang++", "-std=c++20", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                "-fsanitize=address,undefined", "-pthread", "-I" + str(root / "include"), "-I", str(root / "rust/pascal-gpu-ffi/include"),
                str(output / "missing-latch.cpp"), "-o", str(output / "missing-latch")], check=True)
result = subprocess.run([str(output / 'missing-latch')], capture_output=True, text=True, timeout=10)
(output / 'missing-latch.txt').write_text(result.stdout + result.stderr)
assert result.returncode != 0, 'missing runtime latch was accepted'
print('PASS compiling client-start missing-latch control rejected by runtime assertion')
