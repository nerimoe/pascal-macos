"""Compile actual user MEM_FREE/close methods with failing IOKit DMA releases.
Usage: python3 tests/driver/test_user_dma_quarantine.py REPO OUTPUT
ASan/UBSan CPU model only; no actual IOKit, DMA, driver loading or GPU work.
"""
from pathlib import Path
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
def method(signature):
 a=s.index(signature);b=s.index('{',a);d=1;e=b+1
 while d:d+=(s[e]=='{')-(s[e]=='}');e+=1
 return s[a:e]
memory=s[s.index('struct PgMem {'):s.index('class PascalGPUUserClient :')]
case=s[s.index('    case PGPU_SEL_MEM_FREE: {'):s.index('    case PGPU_SEL_VM_BIND: {')]
harness=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "pascal_gpu_uapi.h"
#include "pascal_gpu_ffi.h"
using IOReturn=int;
constexpr int kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnError=3,kIOReturnBusy=4;
void traceClientExit(const void *,const char *){}
struct IOLock{bool held=false;};
void IOLockLock(IOLock *l){assert(!l->held);l->held=true;}
void IOLockUnlock(IOLock *l){assert(l->held);l->held=false;}
int arrays,locks,baseFrees,spacesFreed,vramFrees;
void IOLockFree(IOLock *l){assert(!l->held);--locks;delete l;}
void *IOMallocZero(size_t n){++arrays;return std::calloc(1,n);}
void IOFree(void *p,size_t){assert(p);--arrays;std::free(p);}
int pgpu_space_free(uint32_t s){assert(s==3);++spacesFreed;return PG_OK;}
void pgpu_vram_free(uint64_t a,uint64_t n,uint64_t align){assert(a==0x100000&&n==4096&&align==4096);++vramFrees;}
struct Counts{int clears=0,completes=0,mdDead=0,dmaDead=0;bool failClear=false,detachOnFailure=false,failComplete=false;};
struct MD{
 Counts &c;int refs=1;
 explicit MD(Counts &c):c(c){}
 void retain(){assert(refs>0);++refs;}
 void release(){assert(refs>0);if(!--refs){++c.mdDead;delete this;}}
 int complete(){++c.completes;return c.failComplete?kIOReturnError:kIOReturnSuccess;}
};
using IOMemoryDescriptor=MD;
struct IODMACommand{
 Counts &c;MD *md;
 IODMACommand(Counts &c,MD *md):c(c),md(md){md->retain();}
 int clearMemoryDescriptor(){++c.clears;if(!c.failClear||c.detachOnFailure){assert(md);md->release();md=nullptr;}return c.failClear?kIOReturnError:kIOReturnSuccess;}
 void release(){if(md)md->release();++c.dmaDead;delete this;}
};
struct IOUserClient{bool inactive=false;bool isInactive(){return inactive;}void terminate(){inactive=true;}void free(){++baseFrees;}};
struct PascalGPU{
 IOLock mutex;bool awake=true;int refs=2,failures=0;
 bool lockAwake(){if(!awake)return false;IOLockLock(&mutex);return true;}
 IOLock *lock(){return &mutex;}
 void runtimeFailedLocked(){assert(mutex.held);awake=false;++failures;}
 void release(){--refs;}
};
MEMORY
struct Args{const void *structureInput;size_t structureInputSize;};
class PascalGPUUserClient:public IOUserClient{
public:
 PascalGPU *fGPU;int32_t fSpace=3;PgMem *fMem;PgBinding *fBindings=nullptr,*fBindingsNext=nullptr;uint32_t fBindingCount=0,fBindingCap=0,fMemLow=1;uint64_t fChanEpoch[PGPU_MAX_CHANNELS]={};IOLock *fLock;
 explicit PascalGPUUserClient(PascalGPU &gpu):fGPU(&gpu),fMem(static_cast<PgMem *>(std::calloc(kMaxMem,sizeof(PgMem)))),fLock(new IOLock){++arrays;++locks;}
 void freeBindings();
 void teardown();void free();IOReturn clientClose();IOReturn doMemFree(uint32_t);
 IOReturn dispatch(uint32_t selector,Args *a){
#define IN(T) (a->structureInputSize==sizeof(T)?static_cast<const T *>(a->structureInput):nullptr)
 switch(selector){
 CASE
 default:return kIOReturnBadArgument;
 }
 }
};
METHODS
int main(){int cases=0;
 for(bool closeFirst:{false,true})for(unsigned failedSlot:{1u,2u})for(int mode=0;mode<4;++mode){
  arrays=locks=baseFrees=spacesFreed=vramFrees=0;PascalGPU gpu;PascalGPUUserClient c(gpu);PgMem *table=c.fMem;
  for(auto *p:{&c.fBindings,&c.fBindingsNext})*p=static_cast<PgBinding *>(IOMallocZero(sizeof(PgBinding)));c.fBindingCount=c.fBindingCap=1;
  c.fBindings[0]={0x100000,4096,99,0}; // metadata must be freed even when backing is quarantined
  Counts counts[3];std::vector<MD *> descriptors;std::vector<IODMACommand *> commands;
  for(unsigned i=0;i<3;++i){auto *md=new MD(counts[i]);auto *dma=new IODMACommand(counts[i],md);descriptors.push_back(md);commands.push_back(dma);c.fMem[i+1].md=md;c.fMem[i+1].dma=dma;c.fMem[i+1].size=4096;}
  c.fMem[4].vram=0x100000;c.fMem[4].size=4096;c.fMem[4].align=4096;
  Counts &failed=counts[failedSlot-1];failed.failClear=mode==1||mode==2;failed.detachOnFailure=mode==2;failed.failComplete=mode==3;
  if(!closeFirst){
   pgpu_handle h={failedSlot,0};Args a{&h,sizeof h};
   assert(c.dispatch(PGPU_SEL_MEM_FREE,&a)==(mode?kIOReturnError:kIOReturnSuccess));
   assert(!gpu.mutex.held);
   if(mode){
    assert(c.fMem==table&&table[failedSlot].md==descriptors[failedSlot-1]&&table[failedSlot].dma==commands[failedSlot-1]);
    assert(!failed.mdDead&&!failed.dmaDead&&failed.clears==1&&failed.completes==(mode==3?1:0));
    // Offline dispatch must not retry an uncertain clear/complete or recycle the handle.
    assert(c.dispatch(PGPU_SEL_MEM_FREE,&a)==kIOReturnNotReady);
    assert(failed.clears==1&&failed.completes==(mode==3?1:0));
   }else{
    assert(!table[failedSlot].md&&!table[failedSlot].size&&failed.mdDead==1&&failed.dmaDead==1);
    assert(c.dispatch(PGPU_SEL_MEM_FREE,&a)==kIOReturnBadArgument);
   }
  }
  assert(c.clientClose()==kIOReturnSuccess);assert(!c.fMem&&c.fSpace==-1&&!c.fBindings&&!c.fBindingsNext&&!c.fBindingCount&&!c.fBindingCap);
  assert(gpu.failures==(mode?1:0)&&gpu.awake==!mode&&!gpu.mutex.held&&!c.fLock->held);
  assert(spacesFreed==((!closeFirst&&mode)?0:1));
  assert(arrays==(mode?1:0)&&vramFrees==(mode?0:1));
  for(unsigned i=0;i<3;++i){
   bool released=!mode||(closeFirst&&i<failedSlot-1);
   assert(counts[i].mdDead==(released?1:0)&&counts[i].dmaDead==(released?1:0));
   if(!released)assert(descriptors[i]->refs==(commands[i]->md?2:1));
  }
  assert(c.clientClose()==kIOReturnSuccess);c.free();
  assert(locks==0&&baseFrees==1&&gpu.refs==1&&gpu.failures==(mode?1:0));
  // Model-only cold restart cleanup: the real driver retains all uncertain references.
  for(unsigned i=0;i<3;++i)if(!counts[i].dmaDead){commands[i]->release();descriptors[i]->release();}
  if(mode)IOFree(table,sizeof(PgMem)*kMaxMem);
  assert(arrays==0);
  for(auto &count:counts)assert(count.mdDead==1&&count.dmaDead==1);
  ++cases;
 }
 for(uint32_t handle:{0u,kMaxMem,7u}){
  arrays=locks=baseFrees=spacesFreed=vramFrees=0;PascalGPU gpu;PascalGPUUserClient c(gpu);
  pgpu_handle h={handle,0};Args a{&h,sizeof h};assert(c.dispatch(PGPU_SEL_MEM_FREE,&a)==kIOReturnBadArgument);c.free();
  assert(!arrays&&!locks&&baseFrees==1&&spacesFreed==1&&!gpu.failures&&gpu.refs==1);++cases;
 }
 printf("PASS %d actual user DMA lifecycle cases: successful release, clear/partial-detach/complete failures retain owning references and table, offline/no retry/no handle reuse, partial close and duplicate close; ASan/UBSan CPU model only\n",cases);
}
'''.replace('\nMEMORY\n','\n'+memory+'\n').replace('\n CASE\n','\n'+case+'\n').replace('\nMETHODS\n','\n'+'\n'.join(method(n) for n in ['void PascalGPUUserClient::freeBindings(','IOReturn PascalGPUUserClient::doMemFree(','void PascalGPUUserClient::teardown(','void PascalGPUUserClient::free(','IOReturn PascalGPUUserClient::clientClose('])+'\n')
(out/'user-dma.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-Wno-unused-function','-fsanitize=address,undefined','-I'+str(root/'include'),'-I'+str(root/'rust/pascal-gpu-ffi/include'),str(out/'user-dma.cpp'),'-o',str(out/'user-dma')],check=True)
result=subprocess.run([str(out/'user-dma')],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=10)
(out/'run.txt').write_text(result.stdout)
print(result.stdout,end='')
result.check_returncode()
