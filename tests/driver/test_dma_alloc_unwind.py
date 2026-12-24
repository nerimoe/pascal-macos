"""Compile actual IOKit DMA allocation/map unwind with injected resource failures.
CPU model only; no IOKit, IOMMU or GPU failure injection.
Usage: python3 test_dma_alloc_unwind.py REPO OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
def method(signature):
    a=s.index(signature);b=s.index('{',a);e=b+1;d=1
    while d:d+=(s[e]=='{')-(s[e]=='}');e+=1
    return s[a:e]
methods='\n'.join(method(n) for n in ['bool PascalGPU::cbDmaAlloc(', 'IOReturn PascalGPU::mapMemory(', 'uint32_t PascalGPUUserClient::freeHandle(', 'IOReturn PascalGPUUserClient::mapMem(', 'IOReturn PascalGPUUserClient::doMemNew('])
memory=s[s.index('struct PgMem {'):s.index('class PascalGPUUserClient :')]
startup=next(line.strip() for line in s.splitlines() if line.strip().startswith('fReady = rc == PG_OK'))
harness=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>
#include "pascal_gpu_uapi.h"
#include "pascal_gpu_ffi.h"
using IOReturn=int;using UInt64=uint64_t;using UInt32=uint32_t;using IOOptionBits=unsigned;
constexpr IOReturn kIOReturnSuccess=0,kIOReturnError=1,kIOReturnNoMemory=2,kIOReturnBadArgument=3,kIOReturnNoResources=4;
constexpr unsigned kIODirectionInOut=1,kIOMemoryPhysicallyContiguous=2,kIOMemoryKernelUserShared=4;
constexpr uint64_t kDmaMask=0x000000fffffff000ULL;void *kernel_task=nullptr;
#define GLOG(...) ((void)0)
struct IOBufferMemoryDescriptor;struct IODMACommand;using IOMemoryDescriptor=IOBufferMemoryDescriptor;
struct State{int mode=0,allocs=0,clears=0,completes=0,mdDead=0,dmaDead=0,failures=0;bool dmaAllocFail=false,setFail=false,clearFail=false,completeFail=false,detachFail=false;
 IOBufferMemoryDescriptor *md=nullptr;IODMACommand *dma=nullptr;};
State *state;
struct IOBufferMemoryDescriptor{
 State &s;int refs=1;bool prepared=false;uint64_t length;uint8_t bytes[8192];
 explicit IOBufferMemoryDescriptor(State &s,uint64_t n):s(s),length(n){assert(n<=sizeof(bytes));s.md=this;memset(bytes,0xa5,sizeof(bytes));}
 ~IOBufferMemoryDescriptor(){assert(!prepared);++s.mdDead;s.md=nullptr;}
 static IOBufferMemoryDescriptor *inTaskWithPhysicalMask(void *,IOOptionBits,uint64_t n,uint64_t mask){assert(mask==kDmaMask);++state->allocs;return state->mode==1?nullptr:new IOBufferMemoryDescriptor(*state,n);}
 void retain(){assert(refs>0);++refs;}void release(){assert(refs>0);if(!--refs)delete this;}
 int prepare(){if(s.mode==2)return kIOReturnError;prepared=true;return kIOReturnSuccess;}
 int complete(){assert(prepared);++s.completes;if(s.completeFail)return kIOReturnError;prepared=false;return kIOReturnSuccess;}
 void *getBytesNoCopy(){return bytes;}
};
struct IODMACommand{
 enum{OutputHost64=1,kMapped=2};struct Segment64{uint64_t fIOVMAddr=0,fLength=0;};
 State &s;int refs=1;IOBufferMemoryDescriptor *md=nullptr;
 explicit IODMACommand(State &s):s(s){s.dma=this;}
 ~IODMACommand(){assert(!md);++s.dmaDead;s.dma=nullptr;}
 static IODMACommand *withSpecification(int output,int bits,uint64_t max,int map,uint64_t transfer,uint64_t align,void *){assert(output==OutputHost64&&bits==40&&(max==0||max==4096)&&map==kMapped&&transfer==0&&align==4096);return state->dmaAllocFail?nullptr:new IODMACommand(*state);}
 int setMemoryDescriptor(IOBufferMemoryDescriptor *m){assert(!md);if(s.mode!=12){md=m;md->retain();}return s.setFail?kIOReturnError:kIOReturnSuccess;}
 int clearMemoryDescriptor(){++s.clears;if((!s.clearFail||s.detachFail)&&md){md->release();md=nullptr;}return s.clearFail?kIOReturnError:kIOReturnSuccess;}
 void retain(){assert(refs>0);++refs;}void release(){assert(refs>0);if(!--refs)delete this;}
 int gen64IOVMSegments(UInt64 *off,Segment64 *seg,UInt32 *count){assert(md);if(s.mode==7)return kIOReturnError;*off=md->length;*count=1;seg->fIOVMAddr=0x100000;seg->fLength=md->length;
  if(s.mode==8)*count=2;if(s.mode==9)--*off;if(s.mode==10)--seg->fLength;
  if(s.mode==13)seg->fIOVMAddr=0;if(s.mode==14)++seg->fIOVMAddr;if(s.mode==15)seg->fIOVMAddr=1ULL<<40;if(s.mode==16)seg->fIOVMAddr=(1ULL<<40)-4096;
  return kIOReturnSuccess;}
};
struct OSArray{std::vector<IODMACommand *> values;
 bool setObject(IODMACommand *p){if(state->mode==11)return false;assert(p);p->retain();values.push_back(p);return true;}
 unsigned getCount(){return unsigned(values.size());}
 void clear(){for(auto *p:values)p->release();values.clear();}
};
struct PascalGPU{OSArray *fDma;uint64_t fDmaBytes=0;bool fDmaFailed=false;void *fMapper=nullptr;bool ready=true;unsigned publishes=0;
 void runtimeFailedLocked(){++state->failures;ready=false;}
 void setProperty(const char *,uint64_t,unsigned){++publishes;}
 static bool cbDmaAlloc(void *,uint64_t,uint8_t **,uint64_t *);
 IOReturn mapMemory(IOBufferMemoryDescriptor *,uint64_t,IODMACommand **);
};
MEM_TYPES
// VRAM as a list of free runs; an allocation takes the end of the first run that is long enough
std::vector<uint64_t> runs;std::vector<PgPiece> given;int pieceTables=0;bool failTable=false;
void *IOMallocZero(size_t n){if(failTable)return nullptr;++pieceTables;return std::calloc(1,n);}void IOFree(void *p,size_t){--pieceTables;std::free(p);}
int32_t pgpu_vram_alloc(uint64_t n,uint64_t,uint64_t *pa){for(size_t i=0;i<runs.size();++i)if(runs[i]>=n){runs[i]-=n;*pa=((i+1)<<32)+runs[i];given.push_back({*pa,n});return PG_OK;}return PG_ERR;}
uint64_t pgpu_vram_runs(uint64_t *total){uint64_t best=0;*total=0;for(uint64_t r:runs){*total+=r;if(r>best)best=r;}return best;}
void pgpu_vram_free(uint64_t a,uint64_t n,uint64_t){for(size_t i=0;i<given.size();++i)if(given[i].vram==a){assert(given[i].size==n);given.erase(given.begin()+long(i));return;}assert(!"VRAM freed twice");}
MEM_FUNCS
struct PascalGPUUserClient{PascalGPU *fGPU;std::unique_ptr<PgMem[]> fMem=std::make_unique<PgMem[]>(kMaxMem);uint32_t fMemLow=1;uint32_t freeHandle();IOReturn mapMem(PgMem &,uint32_t);IOReturn doMemNew(const pgpu_mem_new_in *,pgpu_mem_new_out *);};
METHODS
bool startup_ready(int rc,bool fDmaFailed,bool noGr){bool fReady=true;auto bootArg=[&](const char *){return noGr;};STARTUP return fReady;}
void cold_cleanup(State &s,OSArray &array){
 // Model-only cold reset releases references retained by failed virtual calls.
 auto *m=s.md;if(m)m->retain();s.clearFail=s.completeFail=false;
 if(s.dma)s.dma->clearMemoryDescriptor();if(m&&m->prepared)m->complete();
 array.clear();while(s.dma)s.dma->release();while(s.md)s.md->release();
}
int main(){int cases=0;
 for(int mode=0;mode<=16;++mode)for(int failure=0;failure<4;++failure){
  if(failure&&mode!=3&&mode!=4&&mode!=7&&mode!=11&&mode!=12)continue;
  State s;s.mode=mode;state=&s;s.dmaAllocFail=mode==3;s.setFail=mode==4||mode==12;s.clearFail=failure==1||failure==2;s.detachFail=failure==2;s.completeFail=failure==3;
  OSArray a;PascalGPU g{&a};uint8_t *cpu=reinterpret_cast<uint8_t *>(0x1234);uint64_t bus=0xdead;
  bool ok=PascalGPU::cbDmaAlloc(&g,8192,&cpu,&bus);bool good=mode==0||mode==5||mode==6;
  assert(ok==good);
  bool uncertain=!good&&mode!=1&&mode!=2&&((!s.dmaAllocFail&&s.clearFail)||s.completeFail);
  if(good){assert(a.getCount()==1&&g.fDmaBytes==8192&&g.publishes==2&&!g.fDmaFailed&&g.ready);assert(cpu==s.md->bytes&&bus==0x100000);for(int i=0;i<8192;++i)assert(cpu[i]==0);}
  else{assert(cpu==reinterpret_cast<uint8_t *>(0x1234)&&bus==0xdead&&a.getCount()==0&&g.fDmaBytes==0&&!g.publishes);assert(g.fDmaFailed==uncertain&&g.ready==!uncertain);assert(s.failures==int(uncertain));
   assert(startup_ready(PG_OK,g.fDmaFailed,false)==!uncertain);
   if(uncertain){assert(s.md&&!s.mdDead);if(!s.dmaAllocFail)assert(s.dma&&!s.dmaDead);int allocs=s.allocs;assert(!PascalGPU::cbDmaAlloc(&g,4096,&cpu,&bus));assert(s.allocs==allocs);}
   else assert(!s.md&&!s.dma);
  }
  cold_cleanup(s,a);++cases;
 }
 for(int mode:{0,1,2,3,4,12})for(int failure=0;failure<4;++failure){
  if(failure&&mode!=3&&mode!=4&&mode!=12)continue;
  State s;s.mode=mode;state=&s;s.dmaAllocFail=mode==3;s.setFail=mode==4||mode==12;s.clearFail=failure==1||failure==2;s.detachFail=failure==2;s.completeFail=failure==3;
  OSArray a;PascalGPU g{&a};PascalGPUUserClient c{&g};pgpu_mem_new_in in={};in.size=5000;in.align=4096;in.flags=PGPU_MEM_SYSMEM;pgpu_mem_new_out out={};out.handle=0xdead;
  int result=c.doMemNew(&in,&out);bool uncertain=mode!=0&&mode!=1&&mode!=2&&((!s.dmaAllocFail&&s.clearFail)||s.completeFail);
  assert(result==(mode==0?kIOReturnSuccess:uncertain?kIOReturnError:kIOReturnNoMemory));
  assert(g.ready==!uncertain&&s.failures==int(uncertain));
  if(mode==0){assert(out.handle==1&&out.size==8192&&c.fMem[1].md==s.md&&c.fMem[1].dma==s.dma);for(int i=0;i<8192;++i)assert(s.md->bytes[i]==0);}
  else{assert(out.handle==0xdead);if(uncertain){assert(c.fMem[1].md==s.md&&c.fMem[1].size==8192);assert(s.md&&!s.mdDead);if(!s.dmaAllocFail)assert(c.fMem[1].dma==s.dma&&s.dma);}else{assert(!s.md&&!s.dma&&!c.fMem[1].size);}}
  cold_cleanup(s,a);++cases;
 }
 for(int mode=0;mode<6;++mode){State s;state=&s;OSArray a;PascalGPU g{&a};PascalGPUUserClient c{&g};pgpu_mem_new_in in={};in.size=4096;in.align=4096;in.flags=PGPU_MEM_SYSMEM;pgpu_mem_new_out out={};
  if(mode==0)in.size=0;if(mode==1)in.size=(1ULL<<32)+4096;if(mode==2)in.align=4097;if(mode==3)in.flags=99;
  if(mode==4)for(unsigned i=1;i<kMaxMem;++i)c.fMem[i].size=4096;
  if(mode==5)in.flags=PGPU_MEM_VRAM;
  int rc=c.doMemNew(&in,&out);assert(rc==(mode==4?kIOReturnNoResources:mode==5?kIOReturnNoMemory:kIOReturnBadArgument));assert(s.allocs==0&&!s.failures);++cases;
 }
 // VRAM: in one piece while a run is long enough, otherwise in up to 16 pieces of whole 2 MiB pages, keeping 32 MiB for page tables.
 constexpr uint64_t M=1<<20;struct{uint64_t size;std::vector<uint64_t> free;bool failTable;unsigned pieces;bool ok;} vram[]={
  {12*M,{8*M,16*M},false,0,true},{12*M,std::vector<uint64_t>(6,8*M),false,2,true},{12*M+4096,std::vector<uint64_t>(6,8*M),false,2,true},
  {32*M,std::vector<uint64_t>(32,2*M),false,16,true},{34*M,std::vector<uint64_t>(40,2*M),false,0,false},{12*M,std::vector<uint64_t>(5,8*M),false,0,false},
  {12*M,std::vector<uint64_t>(6,8*M),true,0,false},{2*M,std::vector<uint64_t>(64,M),false,0,false}};
 for(auto &v:vram){State s;state=&s;OSArray a;PascalGPU g{&a};PascalGPUUserClient c{&g};pgpu_mem_new_in in={};in.size=v.size;in.align=4096;in.flags=PGPU_MEM_VRAM;pgpu_mem_new_out out={};
  runs=v.free;given.clear();failTable=v.failTable;int rc=c.doMemNew(&in,&out);failTable=false;assert(rc==(v.ok?kIOReturnSuccess:kIOReturnNoMemory)&&!s.failures);
  PgMem &m=c.fMem[1];uint64_t sum=0;for(auto &p:given)sum+=p.size;
  if(v.ok){assert(out.handle==1&&m.size==v.size&&m.pieces==v.pieces&&sum>=v.size&&given.size()==(v.pieces?v.pieces:1));vramFree(m);}else assert(!m.size&&!out.handle);
  assert(given.empty()&&!pieceTables);++cases;
 }
 printf("PASS %d actual DMA allocation/map/MEM_NEW cases: ordinary failure cleanup, partial detach and clear/complete quarantine, unchanged unpublished outputs, allocation latch, segment validation, zeroed successful SYS backing, VRAM in pieces, input guards; ASan/UBSan CPU-only\n",cases);
}
'''.replace('MEM_TYPES',memory[:memory.index('static void vramFree(')]).replace('MEM_FUNCS',memory[memory.index('static void vramFree('):]).replace('METHODS',methods).replace('STARTUP',startup)
cmd=['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-Wno-misleading-indentation','-fsanitize=address,undefined','-I'+str(root/'include'),'-I'+str(root/'rust/pascal-gpu-ffi/include')]
for name,body in {'fixed':harness,
    'internal-release-after-failure':harness.replace('self->fDmaFailed = true;', 'md->release(); self->fDmaFailed = true;'),
    'forget-user-quarantine':harness.replace('fMem[h] = m; /* Retain unpublished backing until cold restart. */','(void)h; /* lost unpublished backing ownership */'),
    'reopen-after-init-failure':harness.replace('&& !fDmaFailed ','').replace('bool fReady=true;', 'bool fReady=true; (void)fDmaFailed;'),
    'discard-map-status':harness.replace('return *dma ? (*dma)->setMemoryDescriptor(md) : kIOReturnNoMemory;', 'if (*dma) { (*dma)->setMemoryDescriptor(md); return kIOReturnSuccess; } return kIOReturnNoMemory;')}.items():
    p=out/(name+'.cpp');p.write_text(body);binary=out/name
    subprocess.run(cmd+[str(p),'-o',str(binary)],check=True)
    result=subprocess.run([str(binary)],capture_output=True,text=True,timeout=15)
    (out/(name+'.txt')).write_text(result.stdout+result.stderr)
    assert (result.returncode==0)==(name=='fixed'),name
    print(result.stdout.strip() if name=='fixed' else 'PASS compiling mutation '+name+' rejected by runtime ownership assertions')
