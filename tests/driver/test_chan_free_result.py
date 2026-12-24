"""Compile actual CHAN_FREE dispatch case; check error propagation before reuse.
Usage: python3 tests/driver/test_chan_free_result.py REPO OUTPUT
CPU model only, no driver or GPU.
"""
from pathlib import Path
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
case=s[s.index('    case PGPU_SEL_CHAN_FREE: {'):s.index('    case PGPU_SEL_EXEC: {')]
harness=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include "pascal_gpu_uapi.h"
using IOReturn=int;
[[maybe_unused]] constexpr int kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnError=3,PG_OK=0;
int backend, calls;
int pgpu_chan_free(uint32_t c){assert(c==1);++calls;return backend;}
struct GPU{bool awake=true,held=false;int failures=0;
 bool lockAwake(){assert(!held);if(!awake)return false;held=true;return true;}
 bool *lock(){return &held;}
 void runtimeFailedLocked(){assert(held);awake=false;++failures;}
};
void IOLockUnlock(bool *held){assert(*held);*held=false;}
struct Arguments{const void *structureInput;unsigned structureInputSize;};
struct Client{GPU *fGPU;uint64_t fChanEpoch[PGPU_MAX_CHANNELS]={};
 bool ownsChan(uint32_t c)const{return c<PGPU_MAX_CHANNELS && fChanEpoch[c];}
 int dispatch(unsigned selector,Arguments *a){
#define IN(T) (a->structureInputSize == sizeof(T) ? (const T *)a->structureInput : nullptr)
 switch(selector){
 CASE
 default:return kIOReturnBadArgument;
 }
 }
};
int main(){
 for(int mode=0;mode<6;++mode){
  GPU gpu;Client c{&gpu,{}};c.fChanEpoch[1]=17;
  pgpu_handle h={1,0};Arguments a{&h,sizeof h};backend=0;calls=0;
  if(mode==1)backend=-1;
  if(mode==2)gpu.awake=false;
  if(mode==3)h.handle=2;
  if(mode==4)a.structureInputSize=0;
  if(mode==5)a.structureInput=nullptr;
  int rc=c.dispatch(PGPU_SEL_CHAN_FREE,&a);
  assert(rc==(mode==0?kIOReturnSuccess:mode==1?kIOReturnError:mode==2?kIOReturnNotReady:kIOReturnBadArgument));
  assert(c.fChanEpoch[1]==(mode==0?0:17));
  assert(calls==(mode<=1?1:0) && !gpu.held && gpu.failures==(mode==1?1:0));
  if(mode==1){assert(c.dispatch(PGPU_SEL_CHAN_FREE,&a)==kIOReturnNotReady);assert(calls==1);}
 }
 puts("PASS 6 actual CHAN_FREE dispatch cases: success, failure/offline, invalid ownership/size/pointer; failed free never reports success or clears epoch");
}
'''.replace('\n CASE\n','\n'+case+'\n')
(out/'free.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined','-I'+str(root/'include'),str(out/'free.cpp'),'-o',str(out/'free')],check=True)
subprocess.run([str(out/'free')],check=True,timeout=10)
