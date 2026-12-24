"""Run actual Rust retirement methods with injected preemption/TLB/runlist failures.
Usage: python3 tests/driver/test_channel_dma_retire.py REPO OUTPUT
CPU control-flow model only; no MMIO, IOMMU, driver loading or GPU execution.
"""
from pathlib import Path
import os
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'rust/nvhw/src/device.rs').read_text()
def method(name):
 a=s.index('fn '+name+'(');b=s.index('{',a);d=1;e=b+1
 while d:d+=(s[e]=='{')-(s[e]=='}');e+=1
 return s[a:e]
harness=r'''
use std::cell::{Cell,RefCell};
#[derive(Debug)] enum GpuError{Gr(&'static str,u32)}
type Result<T>=std::result::Result<T,GpuError>;
#[derive(Clone,Copy)] struct DmaBuf{cpu:usize,iova:u64,size:usize}
struct State{
 stuck:Cell<u32>,current:Cell<u32>,blocked:Cell<bool>,flushed:Cell<bool>,resumed:Cell<bool>,
 fail_flush:Cell<bool>,flushes:Cell<u32>,fail_at_flush:Cell<u32>,fail_resume:Cell<bool>,fail_dma:Cell<u64>,clear:RefCell<Vec<(u32,u64,u64)>>,
 freed:RefCell<Vec<u64>>,resets:RefCell<Vec<(bool,bool)>>,vfree:RefCell<Vec<(u64,u64)>>,destroyed:RefCell<Vec<u32>>,events:RefCell<Vec<String>>,
}
impl State{fn new()->Self{Self{stuck:Cell::new(0),current:Cell::new(0),blocked:Cell::new(false),flushed:Cell::new(false),resumed:Cell::new(false),fail_flush:Cell::new(false),flushes:Cell::new(0),fail_at_flush:Cell::new(0),fail_resume:Cell::new(false),fail_dma:Cell::new(0),clear:RefCell::new(vec![]),freed:RefCell::new(vec![]),resets:RefCell::new(vec![]),vfree:RefCell::new(vec![]),destroyed:RefCell::new(vec![]),events:RefCell::new(vec![])}}
 fn safe(&self){assert!(self.flushed.get()&&self.resumed.get()&&!self.blocked.get());}}
struct Platform<'a>(&'a State);
impl Platform<'_>{
 fn log(&self,_:std::fmt::Arguments<'_>){}
 fn sleep_ms(&self,_:u32){}
 unsafe fn dma_free(&self,b:DmaBuf)->bool{self.0.safe();assert_eq!(b.cpu as u64,b.iova);assert!(b.size>0);
  self.0.events.borrow_mut().push(format!("dma free {}",b.iova));
  if self.0.fail_dma.get()==b.iova{return false;}
  assert!(!self.0.freed.borrow().contains(&b.iova));self.0.freed.borrow_mut().push(b.iova);true}
}
struct Gpu<'a>{p:&'a Platform<'a>,cbc:Option<()>}
impl Gpu<'_>{
 fn wr(&self,r:u32,v:u32){self.p.0.events.borrow_mut().push(format!("write {r:x}={v:x}"));if r==0x2634{self.p.0.current.set(v&0xffff);}}
 fn mask(&self,r:u32,m:u32,v:u32){if r==0x2630{assert_eq!(m,0x24,"a runlist was left out");self.p.0.blocked.set(v!=0);if v!=0{self.p.0.flushed.set(false);self.p.0.resumed.set(false);}if v==0{assert!(self.p.0.flushed.get());}}
  self.p.0.events.borrow_mut().push(format!("mask {r:x}={v:x}"));}
 fn rd(&self,_:u32)->u32{if self.p.0.stuck.get()!=0&&self.p.0.stuck.get()==self.p.0.current.get(){0x0010_0000}else{0}}
 fn engine_chid(&self,_:u32)->Option<u32>{Some(self.p.0.stuck.get())}
 fn vfree(&mut self,a:u64,n:u64,_:u64){self.p.0.safe();self.p.0.vfree.borrow_mut().push((a,n));}
 fn flush_l2(&mut self)->Result<()>{assert_eq!(self.p.0.destroyed.borrow().len(),1);self.p.0.events.borrow_mut().push("l2 flush".into());Ok(())}
 fn runlist_wait(&self,rl:u8)->Result<()>{assert!(self.p.0.flushed.get());
  if rl==5&&self.p.0.fail_resume.get(){Err(GpuError::Gr("resume",0))}else{self.p.0.resumed.set(true);Ok(())}}
}
#[derive(Clone,Copy)] struct Vmm(u32);
impl Vmm{
 fn clear(self,g:&mut Gpu<'_>,a:u64,n:u64)->Result<()>{assert!(g.p.0.blocked.get());g.p.0.clear.borrow_mut().push((self.0,a,n));Ok(())}
 fn invalidate(self,g:&Gpu<'_>)->Result<()>{assert!(g.p.0.blocked.get());
  g.p.0.flushes.set(g.p.0.flushes.get()+1);if g.p.0.fail_flush.get()||g.p.0.fail_at_flush.get()==g.p.0.flushes.get(){Err(GpuError::Gr("flush",0))}else{g.p.0.flushed.set(true);Ok(())}}
 fn destroy(self,g:&mut Gpu<'_>){g.p.0.destroyed.borrow_mut().push(self.0);}
}
#[derive(Clone,Copy)] struct Space{vmm:Vmm}
struct Chan{space:usize,ce:bool,inst:u64,ctx:(u64,u64),error:u32,fence:DmaBuf,kpush:DmaBuf,gpfifo:DmaBuf}
struct Gr{gr_size:u32,runlist:u8,engine_id:u32}
const HUNG:u32=0x100;
const MAX_CHANNELS:usize=3;const FENCE_RING:usize=0x10000;const GPFIFO_ENTRIES:u32=1024;const VA_CHAN_BASE:u64=0x1000_0000;
fn chid(i:usize)->u32{i as u32+1}
mod gpu{pub fn wait(_: &super::Platform<'_>,_:&str,_:u32,f:impl FnOnce()->bool)->super::Result<()>{
 if f(){Ok(())}else{Err(super::GpuError::Gr("preempt",0))}}}
struct Device<'a>{g:Gpu<'a>,gr:Gr,chans:[Option<Chan>;MAX_CHANNELS],spaces:[Option<Space>;2],ce:Option<(u8,Option<u8>)>,
 power_failed:bool,suspended:bool,fail_reset:bool,fail_initial_runlist:bool}
impl Device<'_>{
 fn recover(&mut self,gr:bool,ce:bool){self.g.p.0.resets.borrow_mut().push((gr,ce));if self.fail_reset{self.device_fault(GpuError::Gr("reset failed",0));}else{self.g.p.0.stuck.set(0);}}
 fn release_gr(&mut self){}
 fn runlist_update(&mut self)->Result<()>{if self.fail_initial_runlist{Err(GpuError::Gr("runlist",0))}else{Ok(())}}
 fn runlist_write(&mut self){assert!(self.g.p.0.flushed.get());}
 METHODS
}
fn chan(id:u64,space:usize,ce:bool)->Chan{let b=|n|DmaBuf{cpu:(id*100+n)as usize,iova:id*100+n,size:4096};
 Chan{space,ce,inst:id*4096,ctx:(id*4096+16,id*4096+32),error:0,fence:b(1),kpush:b(2),gpfifo:b(3)}}
fn make<'a>(p:&'a Platform<'a>,ce:bool)->Device<'a>{Device{g:Gpu{p,cbc:Some(())},ce:Some((5,Some(21))),gr:Gr{gr_size:8192,runlist:2,engine_id:0},
 chans:[Some(chan(1,0,ce)),Some(chan(2,1,false)),None],spaces:[Some(Space{vmm:Vmm(0)}),Some(Space{vmm:Vmm(1)})],
 power_failed:false,suspended:false,fail_reset:false,fail_initial_runlist:false}}
fn main(){let mut cases=0;
 for ce in [false,true]{
 for through_space in [false,true]{for mode in 0..11{
  let state=State::new();let p=Platform(&state);let mut d=make(&p,ce);
  if [1,2].contains(&mode){state.stuck.set(1);}
  if mode==2{d.fail_reset=true;}
  if mode==3{state.stuck.set(2);}
  if mode==4{state.fail_flush.set(true);}
  if mode==5{state.fail_resume.set(true);}
  if mode==6{d.fail_initial_runlist=true;}
  if mode==7{d.power_failed=true;}
  if mode==8{d.suspended=true;}
  if mode==9{d.spaces[0]=None;}
  if mode==10{state.fail_dma.set(102);}
  let result=if through_space{d.space_free(0)}else{d.chan_free(1)};
  let failed=mode!=3&&(2..=9).contains(&mode); // 3: another process's hung channel is left alone
assert_eq!(result.is_err(),failed,"mode={mode}, space={through_space}");
  assert!(d.chans[1].is_some()&&d.spaces[1].is_some());
  if failed{
   assert!(d.chans[0].is_some());assert!(state.freed.borrow().is_empty()&&state.vfree.borrow().is_empty()&&state.destroyed.borrow().is_empty());
   if [2,4,5,6,9].contains(&mode)&&!(through_space&&mode==9){assert!(d.power_failed);assert!(state.blocked.get());}
  }else{
   assert!(d.chans[0].is_none());assert_eq!(*state.vfree.borrow(),vec![(4096,4096),(4112,4096),(4128,if ce{4096}else{8192})]);
   assert_eq!(*state.resets.borrow(),if mode==1{vec![(!ce,ce)]}else{vec![]},"the engine that hung is reset, no other");
   assert_eq!(*state.clear.borrow(),vec![(0,VA_CHAN_BASE,8192),(0,VA_CHAN_BASE+0x10_0000,4096),(0,VA_CHAN_BASE+0x20_0000,65536),(0,VA_CHAN_BASE+0x30_0000,4096),(0,VA_CHAN_BASE+0x40_0000,8192)]);
   assert_eq!(*state.freed.borrow(),if mode==10{vec![101,103]}else{vec![101,102,103]});
   if through_space{assert_eq!(*state.destroyed.borrow(),vec![0]);assert_eq!(state.events.borrow().last().unwrap(),"l2 flush");}else{assert!(state.destroyed.borrow().is_empty());}
   let n=state.events.borrow().len();assert!(d.chan_free(1).is_err());assert_eq!(state.events.borrow().len(),n);
  }
  if let Err(GpuError::Gr(message,code))=result{assert!(!message.is_empty());let _=code;}
  cases+=1;
 }}
 // Freeing a channel while another one of the same process hangs kills that one and goes on.
 for fail_reset in [false,true]{
  let state=State::new();let p=Platform(&state);let mut d=make(&p,ce);d.chans[1].as_mut().unwrap().space=0;
  state.stuck.set(2);d.fail_reset=fail_reset;
  assert_eq!(d.chan_free(1).is_err(),fail_reset);assert_eq!(d.power_failed,fail_reset);
  assert_eq!(d.chans[1].as_ref().unwrap().error,if fail_reset{0x4000_0000}else{HUNG});
  assert_eq!(d.chans[0].is_some(),fail_reset);assert_eq!(state.freed.borrow().is_empty(),fail_reset);
  cases+=1;
 }
 // A later channel failing its flush must not destroy the shared address space.
 let state=State::new();let p=Platform(&state);let mut d=make(&p,ce);d.chans[1].as_mut().unwrap().space=0;
 state.fail_at_flush.set(2);assert!(d.space_free(0).is_err());assert_eq!(*state.freed.borrow(),vec![101,102,103]);assert!(d.chans[0].is_none()&&d.chans[1].is_some());assert!(state.destroyed.borrow().is_empty());
 cases+=1;
 }
 println!("PASS {cases} actual Rust channel-DMA retirement cases on GR and on the copy engine: preempt/flush/resume ordering, injected failures retain all targets, own-space mapping removal, no double free, callback failure retention; CPU model only");
}
'''.replace('\n METHODS\n','\n'+'\n'.join(method(n) for n in ['chan_free','retire_channel_mappings','is_ce','runlist_bits','runlist_wait','quiesce_channels','preempt','kill_hung','space_free','vmm','chan_index','chan_va','device_fault'])+'\n')
(out/'retire.rs').write_text(harness)
rustc=os.environ.get('RUSTC','rustc')
subprocess.run([rustc,'--edition=2021','-Dwarnings',str(out/'retire.rs'),'-o',str(out/'retire')],check=True)
subprocess.run([str(out/'retire')],check=True,timeout=10)
