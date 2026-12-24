"""Actual channel constructor/context/RAMFC methods with allocation/map failures.
CPU ownership model only; does not inject failures into hardware.
Usage: python3 test_channel_create_failure.py REPO OUTPUT
"""
from pathlib import Path
import os,subprocess,sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)

def method(file,name):
 s=(root/file).read_text();a=s.index('fn '+name);b=s.index('{',a);d=1;e=b+1
 while d:d+=(s[e]=='{')-(s[e]=='}');e+=1
 return s[a:e]

harness=r'''
#![allow(dead_code)]
use std::cell::{Cell,RefCell};
use std::collections::BTreeMap;
#[derive(Clone,Copy,Debug)]enum GpuError{Gr(&'static str,u32),OutOfVram,OutOfSysmem,NoEngine(&'static str)}
type Result<T>=std::result::Result<T,GpuError>;
#[derive(Clone,Copy,Debug)]struct DmaBuf{iova:u64,size:usize}
impl DmaBuf{fn rd32(self,o:usize)->u32{0x47520000 ^ o as u32}}
struct State{
 allocs:Cell<u32>,fail_alloc:Cell<u32>,maps:Cell<u32>,fail_map:Cell<u32>,fail_runlist:Cell<bool>,
 retain_dma:Cell<u64>,live_vram:RefCell<BTreeMap<u64,u64>>,live_dma:RefCell<BTreeMap<u64,usize>>,
 events:RefCell<Vec<String>>,writes:RefCell<BTreeMap<u64,u32>>,pte:RefCell<BTreeMap<u64,u64>>,
}
impl State{fn new()->Self{Self{allocs:Cell::new(0),fail_alloc:Cell::new(0),maps:Cell::new(0),fail_map:Cell::new(0),fail_runlist:Cell::new(false),retain_dma:Cell::new(0),live_vram:RefCell::new(BTreeMap::new()),live_dma:RefCell::new(BTreeMap::new()),events:RefCell::new(vec![]),writes:RefCell::new(BTreeMap::new()),pte:RefCell::new(BTreeMap::new())}}
 fn alloc(&self)->Option<u64>{let n=self.allocs.get()+1;self.allocs.set(n);self.events.borrow_mut().push(format!("alloc {n}"));if n==self.fail_alloc.get(){None}else{Some(u64::from(n)*0x10000)}}
 fn mapping(&self,va:u64,pa:u64)->Result<()>{let n=self.maps.get()+1;self.maps.set(n);
  assert_eq!(self.allocs.get(),6,"PTEs published before all allocations finish");
  self.pte.borrow_mut().insert(va,pa);self.events.borrow_mut().push(format!("map {n}"));
  if self.fail_map.get()==n{Err(GpuError::Gr("partial PTE or TLB failure",n))}else{Ok(())}}
}
trait Platform{fn state(&self)->&State;fn log(&self,a:std::fmt::Arguments<'_>){self.state().events.borrow_mut().push(a.to_string());}
 unsafe fn dma_free(&self,b:DmaBuf)->bool{let s=self.state();assert_eq!(s.maps.get(),0,"freed a potentially mapped target");
  s.events.borrow_mut().push(format!("dma free {}",b.iova));if s.retain_dma.get()==b.iova{return false;}
  assert_eq!(s.live_dma.borrow_mut().remove(&b.iova),Some(b.size));true}}
struct Test(State);impl Platform for Test{fn state(&self)->&State{&self.0}}
struct Gpu<'a,P:Platform+?Sized>{p:&'a P}
impl<P:Platform+?Sized> Gpu<'_,P>{
 fn valloc(&mut self,n:u64,a:u64)->Result<u64>{assert!(n>0&&n%4096==0&&a==4096);let s=self.p.state();let pa=s.alloc().ok_or(GpuError::OutOfVram)?;assert!(s.live_vram.borrow_mut().insert(pa,n).is_none());Ok(pa)}
 fn dma(&self,n:usize)->Result<DmaBuf>{let s=self.p.state();let pa=s.alloc().ok_or(GpuError::OutOfSysmem)?;assert!(s.live_dma.borrow_mut().insert(pa,n).is_none());Ok(DmaBuf{iova:pa,size:n})}
 fn vfree(&mut self,a:u64,n:u64,_:u64){let s=self.p.state();assert_eq!(s.maps.get(),0);assert_eq!(s.live_vram.borrow_mut().remove(&a),Some(n));s.events.borrow_mut().push(format!("vram free {a}"));}
 fn vwr(&self,a:u64,v:u32){self.p.state().writes.borrow_mut().insert(a,v);}
 fn wr(&self,r:u32,v:u32){self.p.state().events.borrow_mut().push(format!("reg {r:x}={v:x}"));}
 fn mask(&self,r:u32,_:u32,v:u32){self.wr(r,v)}fn rd(&self,_:u32)->u32{0}
 GPU_PREPARED
}
#[derive(Clone,Copy)]struct Vmm{pdb:u64}
impl Vmm{
 fn join<P:Platform+?Sized>(&self,g:&Gpu<'_,P>,_:u64,_:u64){assert_eq!(g.p.state().allocs.get(),6);}
 fn map<P:Platform+?Sized>(&self,g:&Gpu<'_,P>,va:u64,pa:u64,n:u64,sys:bool)->Result<()>{assert!(sys&&n>0);g.p.state().mapping(va,pa)}
 fn map_flags<P:Platform+?Sized>(&self,g:&Gpu<'_,P>,va:u64,pa:u64,n:u64,sys:bool,privileged:bool)->Result<()>{assert!(!sys&&privileged&&n>0);g.p.state().mapping(va,pa)}
}
struct Core{userd:u64}
struct Gr{golden:Option<DmaBuf>,gr_size:u32,runlist:u8,mmio_nr:usize,mmio:[(u32,u32);2]}
impl Gr{CONTEXT}
struct Channel{chid:u32,runlist:u8,inst:u64,vmm:Vmm,gpfifo:DmaBuf,gpfifo_va:u64,put:u32}
struct Chan{space:usize,inst:u64,gpfifo:DmaBuf,fence:DmaBuf,kpush:DmaBuf,put:u32,seq:u64,ctx:(u64,u64),error:u32,ce:bool}
const FENCE_RING:usize=65536;const GPFIFO_ENTRIES:u32=1024;const USERD_STRIDE:u64=512;const VA_CHAN_BASE:u64=0xf010000000;
fn chid(i:usize)->u32{i as u32+1}
struct Device<'a,P:Platform+?Sized>{g:Gpu<'a,P>,core:Core,gr:Gr,chans:[Option<Chan>;3],ce:Option<(u8,Option<u8>)>,power_failed:bool,suspended:bool}
impl<P:Platform+?Sized> Device<'_,P>{
 fn vmm(&self,s:u32)->Result<Vmm>{if s==0{Ok(Vmm{pdb:0x800000})}else{Err(GpuError::Gr("bad space",s))}}
 fn runlist_update(&mut self)->Result<()>{let s=self.g.p.state();let ch=self.chans[0].as_ref().unwrap();assert_eq!(s.maps.get(),maps(ch.ce));assert_eq!(ch.error,0);
  assert_eq!(s.writes.borrow().contains_key(&(ch.inst+0x210)),!ch.ce,"only GR channels have a GR context");s.events.borrow_mut().push("runlist".into());
  if s.fail_runlist.get(){Err(GpuError::Gr("runlist failed",0))}else{Ok(())}}
 CHAN_VA
 RUNLIST_BITS
 DEVICE_FAULT
 NEW
}
// PTE updates of a whole channel: three buffers, plus the GR context and its MMIO list
fn maps(ce:bool)->u32{if ce{3}else{5}}
fn make(p:&Test)->Device<'_,Test>{Device{g:Gpu{p},core:Core{userd:0x900000},gr:Gr{golden:Some(DmaBuf{iova:0,size:0x3000}),gr_size:0x2080,runlist:2,mmio_nr:2,mmio:[(0x404000,1),(0x405000,2)]},chans:[None,None,None],ce:Some((5,Some(21))),power_failed:false,suspended:false}}
fn assert_live(d:&Device<'_,Test>){let s=d.g.p.state();let ch=d.chans[0].as_ref().unwrap();assert_eq!(s.live_vram.borrow().len(),3);assert_eq!(s.live_dma.borrow().len(),3);
 assert_eq!(s.live_vram.borrow()[&ch.ctx.1],if ch.ce{0x1000}else{0x3000});
 for a in [ch.inst,ch.ctx.0,ch.ctx.1]{assert!(s.live_vram.borrow().contains_key(&a));}
 for b in [ch.fence,ch.kpush,ch.gpfifo]{assert_eq!(s.live_dma.borrow().get(&b.iova),Some(&b.size));}}
fn main(){let mut cases=0;
 for ce in [false,true]{
 for failed in 1..=6{
  let p=Test(State::new());p.0.fail_alloc.set(failed);let mut d=make(&p);assert!(d.chan_new(0,ce).is_err());
  assert!(d.chans.iter().all(Option::is_none)&&!d.power_failed);assert_eq!(p.0.maps.get(),0);assert!(p.0.live_vram.borrow().is_empty()&&p.0.live_dma.borrow().is_empty());assert!(p.0.writes.borrow().is_empty());
  p.0.fail_alloc.set(0);p.0.allocs.set(0);assert_eq!(d.chan_new(0,ce).unwrap(),1);assert_live(&d);cases+=1;
 }
 for fail_map in 1..=maps(ce){
  let p=Test(State::new());p.0.fail_map.set(fail_map);let mut d=make(&p);assert!(d.chan_new(0,ce).is_err());assert!(d.power_failed);assert_live(&d);assert_eq!(d.chans[0].as_ref().unwrap().error,0x40000000);
  assert_eq!(p.0.maps.get(),fail_map);assert!(!p.0.events.borrow().iter().any(|s|s.contains(" free ")));
  assert!(p.0.events.borrow().contains(&"reg 2630=24".into()),"both runlists blocked");let before=p.0.allocs.get();assert!(d.chan_new(0,ce).is_err());assert_eq!(p.0.allocs.get(),before);cases+=1;
 }
 {let p=Test(State::new());p.0.fail_runlist.set(true);let mut d=make(&p);assert!(d.chan_new(0,ce).is_err());assert!(d.power_failed);assert_live(&d);assert!(!p.0.events.borrow().iter().any(|s|s.contains(" free ")));cases+=1;}
 for mode in 0..7{
  let p=Test(State::new());let mut d=make(&p);
  match mode{0=>d.power_failed=true,1=>d.suspended=true,2=>d.gr.golden=None,3=>d.gr.gr_size=0xc00001,4=>{},5=>{
   let ch=||Chan{space:0,inst:1,gpfifo:DmaBuf{iova:1,size:1},fence:DmaBuf{iova:2,size:1},kpush:DmaBuf{iova:3,size:1},put:0,seq:0,ctx:(1,2),error:0,ce};d.chans=[Some(ch()),Some(ch()),Some(ch())];},6=>{if !ce{continue;}d.ce=None;},_=>unreachable!()}
  assert!(d.chan_new(if mode==4{1}else{0},ce).is_err());assert_eq!(p.0.allocs.get(),0);cases+=1;
 }
 {let p=Test(State::new());p.0.fail_alloc.set(6);p.0.retain_dma.set(4*0x10000);let mut d=make(&p);assert!(d.chan_new(0,ce).is_err());assert!(!d.power_failed&&d.chans[0].is_none());assert!(p.0.live_vram.borrow().is_empty());assert_eq!(p.0.live_dma.borrow().len(),1);assert!(p.0.live_dma.borrow().contains_key(&(4*0x10000)));cases+=1;}
 {let p=Test(State::new());let mut d=make(&p);assert_eq!(d.chan_new(0,ce).unwrap(),1);assert_live(&d);assert!(!d.power_failed);let ch=d.chans[0].as_ref().unwrap();assert_eq!((ch.space,ch.put,ch.seq,ch.error,ch.ce),(0,0,0,0,ce));assert_eq!(p.0.maps.get(),maps(ce));assert_eq!(p.0.pte.borrow().len(),maps(ce) as usize);
  let line=if ce{"channel 1: runlist 5,"}else{"channel 1: runlist 2,"};assert!(p.0.events.borrow().iter().any(|s|s.starts_with(line)));cases+=1;}
 }
 println!("PASS {cases} actual constructor/context/RAMFC scenarios on GR and on the copy engine: allocation failures reclaimed and retried, partial mapping and runlist failures pin resources/offline, precondition guards, failed DMA release quarantined, successful construction; CPU-only");
}
'''
harness=harness.replace('GPU_PREPARED',method('rust/nvhw/src/gpu.rs','channel_setup_prepared(')).replace('CONTEXT',method('rust/nvhw/src/gr.rs','channel_ctx_into<')).replace('CHAN_VA',method('rust/nvhw/src/device.rs','chan_va(')).replace('DEVICE_FAULT',method('rust/nvhw/src/device.rs','device_fault(')).replace('RUNLIST_BITS',method('rust/nvhw/src/device.rs','runlist_bits(')).replace('NEW',method('rust/nvhw/src/device.rs','chan_new('))
(out/'create.rs').write_text(harness)
rustc=os.environ.get('RUSTC','rustc')
subprocess.run([rustc,'--edition=2024','-Dwarnings',str(out/'create.rs'),'-o',str(out/'create')],check=True)
result=subprocess.run([str(out/'create')],capture_output=True,text=True,timeout=15)
(out/'create-run.txt').write_text(result.stdout+result.stderr);print(result.stdout,end='');result.check_returncode()
# These alternatives compile; each must fail an ownership assertion at runtime.
for name,old,new in [
 ('leak-unmapped-vram','self.g.vfree(addr, len, 0x1000);','let _ = (addr, len);'),
 ('leak-unmapped-dma','unsafe { self.g.p.dma_free(buf) }','true'),
 ('continue-after-partial-map','self.device_fault(e);','let _ = e;'),
]:
 assert old in harness,name
 p=out/(name+'.rs');p.write_text(harness.replace(old,new,1));exe=out/name
 subprocess.run([rustc,'--edition=2024','-Dwarnings',str(p),'-o',str(exe)],check=True)
 result=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
 (out/(name+'.txt')).write_text(result.stdout+result.stderr)
 assert result.returncode!=0 and 'panicked at' in result.stderr,name
 print('PASS runtime rejection of compiling mutation:',name)

source=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
a=source.index('    case PGPU_SEL_CHAN_NEW: {');b=source.index('    case PGPU_SEL_CHAN_FREE: {',a)
cpp=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <climits>
using IOReturn=int;
constexpr int PGPU_SEL_CHAN_NEW=5,PGPU_MAX_CHANNELS=128,PG_OK=0;
constexpr int kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnNoResources=3;
struct Lock{bool held=false;};
static Lock *active=nullptr;static bool copied=false;static int result=1,freeResult=0,polls=0,frees=0;static uint32_t errors=0;
static void IOLockUnlock(Lock*p){assert(p->held);p->held=false;}
struct GPU{Lock mutex;bool awake=true;unsigned failures=0;
 bool lockAwake(){assert(!mutex.held);if(!awake)return false;mutex.held=true;active=&mutex;return true;}
 Lock*lock(){return &mutex;}void runtimeFailedLocked(){assert(mutex.held);awake=false;++failures;}};
static int32_t pgpu_chan_new(uint32_t s,bool copy){assert(active&&active->held&&s==0);copied=copy;return result;}
static bool pgpu_runtime_failed(){assert(active&&active->held);++polls;return (errors & 0x40000000) != 0;}
static int32_t pgpu_chan_free(uint32_t c){assert(active&&active->held&&c>=128);++frees;return freeResult;}
struct pgpu_chan_new_out{uint32_t chan,pad;};struct pgpu_chan_new_in{uint32_t flags,pad;};constexpr uint32_t PGPU_CHAN_COPY=1;
struct Client{GPU*fGPU;int fSpace=0;uint64_t fNextChanEpoch=0;uint64_t fChanEpoch[128]={};
 IOReturn dispatch(uint32_t sel,pgpu_chan_new_out *output,const pgpu_chan_new_in *input=nullptr){
 #define OUT(T) output
 #define IN(T) input
 switch(sel){CASE default:return kIOReturnBadArgument;}
 #undef OUT
 #undef IN
 }};
int main(){unsigned cases=0;
 for(int mode=0;mode<9;++mode){GPU gpu;Client client{&gpu};pgpu_chan_new_out out{0xdead,0xdead};
  result=1;freeResult=0;polls=frees=0;errors=0;
  if(mode==1)gpu.awake=false;
  if(mode==2)result=-1;
  if(mode==3){result=-1;errors=0x40000000;}
  if(mode==4){result=-1;errors=0x100;}
  if(mode==5)result=128;
  if(mode==6){result=128;freeResult=-1;}
  if(mode==7)client.fNextChanEpoch=UINT64_MAX;
  auto rc=client.dispatch(5,mode==8?nullptr:&out);
  assert(!gpu.mutex.held);
  assert(rc==(mode==8?kIOReturnBadArgument:mode==1?kIOReturnNotReady:((mode>=2&&mode<=6)?kIOReturnNoResources:kIOReturnSuccess)));
  assert(gpu.failures==unsigned(mode==3||mode==6));assert(polls==int(mode>=2&&mode<=4));assert(frees==int(mode==5||mode==6));
  if(rc==kIOReturnSuccess){assert(out.chan==1&&out.pad==0&&client.fChanEpoch[1]==1);}
  else{assert(out.chan==0xdead&&client.fChanEpoch[1]==0);}
  ++cases;
 }
 for(uint32_t flags=0;flags<4;++flags){GPU gpu;Client client{&gpu};pgpu_chan_new_out out{0xdead,0xdead};pgpu_chan_new_in in{flags,0};
  result=1;freeResult=0;polls=frees=0;errors=0;copied=false;
  assert(client.dispatch(5,&out,&in)==(flags>1?kIOReturnBadArgument:kIOReturnSuccess));
  assert(!gpu.mutex.held&&!gpu.failures&&copied==(flags==1)&&out.chan==(flags>1?0xdeadu:1u));++cases;
 }
 std::printf("PASS %u actual C++ CHAN_NEW dispatch scenarios: fatal latch under lock, ordinary OOM, unrelated error, invalid returned id cleanup, ownership epoch and wrap, offline/argument guards, copy flag; CPU-only\n",cases);
}
'''.replace('CASE',source[a:b])
(out/'dispatch.cpp').write_text(cpp)
command=['xcrun','clang++','-std=c++20','-Wall','-Wextra','-Werror','-fsanitize=address,undefined','-fno-omit-frame-pointer',str(out/'dispatch.cpp'),'-o',str(out/'dispatch')]
subprocess.run(command,check=True)
result=subprocess.run([str(out/'dispatch')],capture_output=True,text=True,timeout=15)
(out/'dispatch-run.txt').write_text(result.stdout+result.stderr);print(result.stdout,end='');result.check_returncode()
# Removing the shell latch must not turn a fatal Rust constructor error into a live shell.
old='if (c < 0 && pgpu_runtime_failed())'
assert old in cpp
bad=out/'dispatch-no-latch.cpp';bad.write_text(cpp.replace(old,'if (c < 0 && !pgpu_runtime_failed())',1))
subprocess.run(command[:-3]+[str(bad),'-o',str(out/'dispatch-no-latch')],check=True)
result=subprocess.run([str(out/'dispatch-no-latch')],capture_output=True,text=True,timeout=15)
(out/'dispatch-no-latch.txt').write_text(result.stdout+result.stderr)
assert result.returncode!=0 and 'Assertion failed' in result.stderr
print('PASS runtime rejection of compiling C++ shell-latch mutation')
