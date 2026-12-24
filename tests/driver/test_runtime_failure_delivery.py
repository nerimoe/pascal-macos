"""Actual IRQ/IOKit failure delivery with CPU-only injected backend states.
Usage: python3 test_runtime_failure_delivery.py REPO OUTPUT
No IOKit, MMIO, GPU reset or real timer is exercised.
"""
from pathlib import Path
import os,subprocess,sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
cpp=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
rust=(root/'rust/nvhw/src/device.rs').read_text()
ffi=(root/'rust/pascal-gpu-ffi/src/lib.rs').read_text()
def method(source,name):
 a=source.index(name);b=source.index('{',a);e=b+1;depth=1
 while depth:depth+=(source[e]=='{')-(source[e]=='}');e+=1
 return source[a:e]
methods='\n'.join(method(cpp,name) for name in ['void PascalGPU::handleIrq(', 'void PascalGPU::handlePowerTimer(', 'void PascalGPU::runtimeFailedLocked('])
model=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#define GLOG(...) ((void)0)
static char gWake[64];
struct IOLock{bool held=false;unsigned wakes=0;};
void IOLockLock(IOLock *l){assert(l&&!l->held);l->held=true;}
void IOLockUnlock(IOLock *l){assert(l&&l->held);l->held=false;}
void IOLockWakeup(IOLock *l,void *,bool){assert(l&&l->held);++l->wakes;}
struct PCI{bool bus=true;unsigned changes=0;void setBusMasterEnable(bool v){assert(!v);bus=v;++changes;}};
struct IOTimerEventSource{unsigned cancelled=0,scheduled=0;void cancelTimeout(){++cancelled;}void setTimeoutMS(unsigned n){assert(n==100);++scheduled;}};
struct IOInterruptEventSource{unsigned disabled=0;void disable(){++disabled;}};
struct OSNumber{static OSNumber *withNumber(uint64_t,unsigned){static OSNumber n;return &n;}void release(){}};
struct PascalGPU{
 IOLock gpuLock,waitLock;IOLock *fLock=&gpuLock,*fWaitLock=&waitLock;
 bool fReady=true,fAsleep=false;PCI pci;PCI *fPCI=&pci;
 IOTimerEventSource timer;IOTimerEventSource *fPowerTimer=&timer;
 IOInterruptEventSource irq;IOInterruptEventSource *fIrq=&irq;
 uint64_t fIrqGen=0,fIrqCount=0,fUtilBusy=0,fUtilMark=0;unsigned fUtilTicks=0,properties=0;
 void setProperty(const char *,const char *){++properties;}
 void setProperty(const char *,OSNumber *){++properties;}
 void setProperty(const char *,uint64_t,unsigned){++properties;}
 void handleIrq(IOInterruptEventSource *,int);void handlePowerTimer(IOTimerEventSource *);void runtimeFailedLocked();
};
PascalGPU *active=nullptr;bool backendFailed=false,failInCall=false;unsigned irqCalls=0,tickCalls=0,queries=0;
uint32_t pgpu_irq(){assert(active&&active->gpuLock.held);++irqCalls;backendFailed|=failInCall;return 0;}
void pgpu_power_tick(){assert(active&&active->gpuLock.held);++tickCalls;backendFailed|=failInCall;}
bool pgpu_runtime_failed(){assert(active&&active->gpuLock.held);++queries;return backendFailed;}
uint64_t pgpu_busy_ns(){return 0;}
uint64_t pgpu_busy_mark_ns(){return 0;}
METHODS
int main(){unsigned checked=0;
 for(unsigned state=0;state<3;++state)for(unsigned callback=0;callback<2;++callback)for(unsigned fatal=0;fatal<2;++fatal){
  PascalGPU g;g.fReady=state!=2;g.fAsleep=state==1;active=&g;
  backendFailed=false;failInCall=fatal;irqCalls=tickCalls=queries=0;
  bool ran=state==0,failed=ran&&fatal;
  auto call=[&]{if(callback)g.handlePowerTimer(&g.timer);else g.handleIrq(&g.irq,1);};call();
  assert(irqCalls==unsigned(ran&&!callback)&&tickCalls==unsigned(ran&&callback)&&queries==unsigned(ran));
  assert(g.pci.bus==!failed&&g.pci.changes==unsigned(failed));
  assert(g.fReady==((state!=2)&&!failed));assert(g.timer.cancelled==unsigned(failed));assert(g.irq.disabled==unsigned(failed));
  assert(g.timer.scheduled==unsigned(ran&&callback&&!fatal));
  assert(!g.gpuLock.held&&!g.waitLock.held);
  if(failed){auto n=irqCalls+tickCalls;call();assert(irqCalls+tickCalls==n&&g.timer.scheduled==0);assert(g.gpuLock.wakes==1);}
  ++checked;
 }
 // Timer-only operation and partially configured event sources still fail closed.
 for(unsigned absent=0;absent<3;++absent){PascalGPU g;active=&g;backendFailed=false;failInCall=true;
  if(absent!=1)g.fIrq=nullptr;if(absent!=0)g.fPowerTimer=nullptr;
  g.handlePowerTimer(&g.timer);assert(!g.fReady&&!g.pci.bus&&g.timer.scheduled==0);++checked;
 }
 printf("PASS %u actual IOKit IRQ/timer/latch scenarios; fatal state disables DMA and is never rescheduled\n",checked);
}
'''.replace('METHODS',methods)
def run_cpp(label,text,ok):
 p=out/(label+'.cpp');p.write_text(text)
 subprocess.run(['xcrun','clang++','-std=c++20','-Wall','-Wextra','-Werror','-O1','-g','-fsanitize=address,undefined','-I',str(root/'include'),str(p),'-o',str(out/label)],check=True)
 with (out/(label+'.txt')).open('w') as log:rc=subprocess.run([str(out/label)],stdout=log,stderr=subprocess.STDOUT,timeout=10).returncode
 assert (rc==0)==ok,(label,rc)
 if ok:print((out/(label+'.txt')).read_text(),end='')
run_cpp('delivery',model,True)
old='if (pgpu_runtime_failed())';assert model.count(old)==2
run_cpp('ignore-irq-failure',model.replace(old,'if (false && pgpu_runtime_failed())',1),False)
old='else\n            src->setTimeoutMS(100);';assert old in model
run_cpp('reschedule-failed-timer',model.replace(old,'src->setTimeoutMS(100);',1),False)
start=cpp.index('    case PGPU_SEL_EXEC: {');end=cpp.index('    case PGPU_SEL_TIME: {',start)
exec_model=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include "pascal_gpu_uapi.h"
using IOReturn=int;using PgExecEntry=pgpu_exec_entry;
constexpr int PG_OK=0,kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnError=3;
struct Lock{bool held=false;};Lock *active=nullptr;
void IOLockUnlock(Lock *l){assert(l&&l->held);l->held=false;}
struct GPU{Lock mutex;bool awake=true;unsigned failures=0;
 bool lockAwake(){assert(!mutex.held);if(!awake)return false;mutex.held=true;active=&mutex;return true;}
 Lock *lock(){return &mutex;}void runtimeFailedLocked(){assert(mutex.held);awake=false;++failures;}
};
int backendResult=PG_OK;bool backendFailed=false;unsigned calls=0,queries=0;
int pgpu_exec(uint32_t chan,const PgExecEntry *entries,uint32_t count,uint64_t *seq){
 assert(active&&active->held&&chan==1&&count<=PGPU_EXEC_MAX&&entries);++calls;
 if(backendResult==PG_OK)*seq=7;return backendResult;
}
bool pgpu_runtime_failed(){assert(active&&active->held);++queries;return backendFailed;}
struct Client{GPU *fGPU;bool ownsChan(uint32_t chan){return chan==1;}
 IOReturn dispatch(uint32_t selector,const pgpu_exec_in *input,pgpu_exec_out *output){
 #define IN(T) input
 #define OUT(T) output
 switch(selector){CASE default:return kIOReturnBadArgument;}
 #undef IN
 #undef OUT
 }};
int main(){unsigned checked=0;
 for(unsigned mode=0;mode<10;++mode){GPU gpu;Client client{&gpu};pgpu_exec_in in{};pgpu_exec_out out{0xdead};
  in.chan=1;in.count=1;backendResult=PG_OK;backendFailed=false;calls=queries=0;
  if(mode==1)backendResult=-1;
  if(mode==2){backendResult=-1;backendFailed=true;}
  if(mode==3)gpu.awake=false;
  if(mode==6)in.chan=2;
  if(mode==7)in.count=PGPU_EXEC_MAX+1;
  if(mode==8)in.count=0;
  if(mode==9)in.count=PGPU_EXEC_MAX;
  auto rc=client.dispatch(PGPU_SEL_EXEC,mode==4?nullptr:&in,mode==5?nullptr:&out);
  bool ran=mode<3||mode>=8,success=mode==0||mode>=8;
  assert(rc==(success?kIOReturnSuccess:mode<3?kIOReturnError:mode==3?kIOReturnNotReady:kIOReturnBadArgument));
  assert(calls==unsigned(ran)&&queries==unsigned(mode==1||mode==2));
  assert(gpu.failures==unsigned(mode==2)&&gpu.awake==(mode!=2&&mode!=3));
  assert(out.seq==(success?7:0xdead)&&!gpu.mutex.held);++checked;
 }
 printf("PASS %u actual C++ EXEC scenarios; fatal backend failure latches under lock, ordinary errors and argument guards preserve ownership\n",checked);
}
'''.replace('CASE',cpp[start:end])
run_cpp('exec-delivery',exec_model,True)
old='if (rc != PG_OK && pgpu_runtime_failed())';assert old in exec_model
run_cpp('ignore-exec-failure',exec_model.replace(old,'if (false && rc != PG_OK && pgpu_runtime_failed())',1),False)
rmodel=r'''
use std::cell::{Cell,RefCell};
const PMC_IRQ_MASK:u32=0x100;
struct Gpu{pmc:u32,reads:Cell<u32>,writes:RefCell<Vec<(u32,u32)>>}
impl Gpu{fn rd(&self,r:u32)->u32{assert_eq!(r,0x100);self.reads.set(self.reads.get()+1);self.pmc}fn wr(&self,r:u32,v:u32){self.writes.borrow_mut().push((r,v));}}
struct Device{g:Gpu,power_failed:bool,suspended:bool,fail_service:bool,calls:u32}
impl Device{
 fn service(&mut self)->u32{self.calls+=1;if self.fail_service{self.power_failed=true;}0}
 GETTER
 IRQ
}
static mut BACKEND:Option<Device>=None;
fn dev()->Option<&'static mut Device>{unsafe{(&mut *core::ptr::addr_of_mut!(BACKEND)).as_mut()}}
FFI
fn make(failed:bool,suspended:bool,pmc:u32,fail_service:bool)->Device{Device{g:Gpu{pmc,reads:Cell::new(0),writes:RefCell::new(Vec::new())},power_failed:failed,suspended,fail_service,calls:0}}
fn main(){let mut checked=0;
 for failed in [false,true]{for suspended in [false,true]{for pmc in [0,0x100]{for fail_service in [false,true]{
  let mut d=make(failed,suspended,pmc,fail_service);let result=d.irq();let ran=!failed&&!suspended;let fatal=ran&&pmc==0x100&&fail_service;
  assert_eq!(result,if ran{pmc}else{0});assert_eq!(d.calls,u32::from(ran&&pmc==0x100));
  assert_eq!(d.g.reads.get(),u32::from(ran));assert_eq!(d.runtime_failed(),failed||fatal);
  let writes=d.g.writes.borrow();if !ran{assert!(writes.is_empty());}else if fatal{assert_eq!(&*writes,&[(0x180,0xffff_ffff)]);}else{assert_eq!(&*writes,&[(0x180,0xffff_ffff),(0x160,PMC_IRQ_MASK),(0x88704,0)]);}
  checked+=1;
 }}}}
 assert!(pgpu_runtime_failed());checked+=1;
 for failed in [false,true]{unsafe{BACKEND=Some(make(failed,false,0,false));}assert_eq!(pgpu_runtime_failed(),failed);checked+=1;}
 println!("PASS {checked} actual Rust IRQ/status/FFI scenarios; no MSI rearm after fatal service and absent backend is offline");
}
'''.replace('\n GETTER\n','\n'+method(rust,'pub fn runtime_failed(')+'\n').replace('\n IRQ\n','\n'+method(rust,'pub fn irq(')+'\n').replace('\nFFI\n','\n'+method(ffi,'pub extern "C" fn pgpu_runtime_failed(')+'\n')
def run_rust(label,text,ok):
 p=out/(label+'.rs');p.write_text(text)
 subprocess.run([os.environ.get('RUSTC','rustc'),'--edition=2024','-Dwarnings','-Copt-level=1',str(p),'-o',str(out/label)],check=True)
 with (out/(label+'.txt')).open('w') as log:rc=subprocess.run([str(out/label)],stdout=log,stderr=subprocess.STDOUT,timeout=10).returncode
 assert (rc==0)==ok,(label,rc)
 if ok:print((out/(label+'.txt')).read_text(),end='')
run_rust('irq-status',rmodel,True)
old='if self.power_failed { return pmc; }';assert old in rmodel
run_rust('rearm-after-fatal',rmodel.replace(old,'',1),False)
old='map_or(true,';assert old in rmodel
run_rust('missing-backend-ready',rmodel.replace(old,'map_or(false,',1),False)
print('PASS five compiling negative controls rejected at runtime; CPU models only')
