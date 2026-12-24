"""Compile the actual doWait method with controlled threaded revocation (CPU model).
Usage: python3 tests/driver/test_wait_ownership.py REPO OUTPUT_DIR
Requires macOS xcrun/clang++; does not load a kext or access a GPU.
"""
from pathlib import Path
import re,subprocess,sys
root=Path(sys.argv[1]); out=Path(sys.argv[2]);out.mkdir(parents=True,exist_ok=True)
s=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
method=s[s.index('IOReturn PascalGPUUserClient::doWait('):s.index('IOReturn PascalGPUUserClient::externalMethod(')]
owns=re.search(r'    bool ownsChan\(uint32_t c\) const \{[^\n]+',s).group(0)
harness=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <mutex>
#include <thread>
#include "pascal_gpu_uapi.h"
using IOReturn=int;
constexpr int kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnError=3,PG_OK=0,kMillisecondScale=1;
using IOLock=std::mutex;
void IOLockLock(IOLock *l){l->lock();}
void IOLockUnlock(IOLock *l){l->unlock();}
void clock_interval_to_deadline(uint32_t t,int,uint64_t *d){*d=t;}
void nanoseconds_to_absolutetime(uint64_t t,uint64_t *d){*d=t;}
void clock_get_uptime(uint64_t *n){*n=1;}
#define GLOG(...) ((void)0)
std::function<void()> onSleep;
void IOSleep(int){ if(onSleep)onSleep(); }
struct GPU {
 std::mutex mutex; bool awake=true,irq=true;unsigned failures=0;
 bool irqOn(){return irq;}
 uint64_t irqGen(){return 1;}
 bool lockAwake(){if(!awake)return false;mutex.lock();return true;}
 IOLock *lock(){return &mutex;}
 void sleepIrq(uint64_t,uint64_t){IOSleep(1);}
 void runtimeFailedLocked(){awake=false;++failures;}
};
uint64_t completion=0;uint32_t channelError=0;int backendRc=PG_OK,calls=0,foreignReads=0;bool revoked=false;
bool fatalRuntime=false,fatalOnPoll=false;
void pgpu_poll_errors(){if(fatalOnPoll)fatalRuntime=true;}
bool pgpu_runtime_failed(){return fatalRuntime;}
int pgpu_completed(uint32_t,uint64_t *done){calls++;if(revoked){foreignReads++;*done=99;}else *done=completion;return backendRc;}
uint32_t pgpu_chan_error(uint32_t){return channelError;}
class PascalGPUUserClient {
public:
 GPU *fGPU; int fSpace=0; IOLock clientMutex; IOLock *fLock=&clientMutex;
 uint64_t fChanMask[PGPU_MAX_CHANNELS/64]={};
 uint64_t fChanEpoch[PGPU_MAX_CHANNELS]={};
 OWNERSHIP
 IOReturn doWait(const pgpu_wait_in *,pgpu_wait_out *);
};
METHOD
int main(){
 int cases=0;
 for(bool irq:{false,true}){
  for(int mode=0;mode<11;mode++){
   GPU gpu;gpu.irq=irq;PascalGPUUserClient client;client.fGPU=&gpu;
   client.fChanMask[0]=2;client.fChanEpoch[1]=1;
   completion=0;channelError=0;backendRc=PG_OK;calls=0;foreignReads=0;revoked=false;
   fatalRuntime=mode==9;fatalOnPoll=mode==10;
   pgpu_wait_in input={};input.chan=1;input.seq=5;input.timeout_ms=100;
   pgpu_wait_out output={};
   if(mode==3)completion=5;
   if(mode==4)channelError=1;
   if(mode==5)input.timeout_ms=0;
   if(mode==6)gpu.awake=false;
   if(mode==7)input.chan=0;
   if(mode==8)input.chan=PGPU_MAX_CHANNELS;
   if(mode>=9)completion=5; // A stale completed fence must not hide fatal state.
   onSleep=[&]{
    std::thread revoke([&]{
    assert(client.clientMutex.try_lock()); // WAIT must never sleep with the client lock.
    if(mode==0){client.fChanMask[0]=0;client.fChanEpoch[1]=0;}
    if(mode==1){client.fChanEpoch[1]=2;} // same numeric id, new channel owned by this client
    if(mode==2){client.fSpace=-1;client.fChanMask[0]=0;client.fChanEpoch[1]=0;}
    revoked=true;client.clientMutex.unlock();
    });revoke.join();
   };
   auto rc=client.doWait(&input,&output);
   assert(foreignReads==0);
   if(mode<=1)assert(rc==kIOReturnBadArgument && calls==1);
   if(mode==2)assert(rc==kIOReturnNotReady && calls==1);
   if(mode==3)assert(rc==kIOReturnSuccess && output.completed==5 && output.status==0);
   if(mode==4)assert(rc==kIOReturnSuccess && output.status==2);
   if(mode==5)assert(rc==kIOReturnSuccess && output.status==1);
   if(mode==6)assert(rc==kIOReturnNotReady && calls==0);
   if(mode==7||mode==8)assert(rc==kIOReturnBadArgument && calls==0);
   if(mode>=9)assert(rc==kIOReturnNotReady && calls==0 && gpu.failures==1 && output.completed==0);
   assert(client.clientMutex.try_lock());client.clientMutex.unlock();
   assert(gpu.mutex.try_lock());gpu.mutex.unlock();cases++;
  }
 }
 printf("PASS %d actual doWait cases: revoked/reused/closed, MSI/poll, completion/error/timeout/offline/fatal; no foreign reads or held locks\n",cases);
}
'''.replace('OWNERSHIP',owns.strip()).replace('METHOD',method)
(out/'wait.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-Wall','-Wextra','-Werror','-O1','-g','-fsanitize=address,undefined','-pthread','-I'+str(root/'include'),str(out/'wait.cpp'),'-o',str(out/'wait')],check=True)
subprocess.run([str(out/'wait')],check=True,timeout=10)
bad = out/'wait-ignore-fatal.cpp'
bad.write_text(harness.replace('if (pgpu_runtime_failed()) {', 'if (false && pgpu_runtime_failed()) {', 1))
subprocess.run(['xcrun','clang++','-std=c++20','-Wall','-Wextra','-Werror','-O1','-g','-fsanitize=address,undefined','-pthread','-I'+str(root/'include'),str(bad),'-o',str(out/'wait-ignore-fatal')],check=True)
with (out/'wait-ignore-fatal.txt').open('w') as log:
    result=subprocess.run([str(out/'wait-ignore-fatal')],stdout=log,stderr=subprocess.STDOUT,timeout=10)
assert result.returncode != 0, 'missing fatal latch was accepted'
print('PASS compiled missing-fatal control rejected at runtime; CPU model only')
