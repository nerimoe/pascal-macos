"""Run actual Rust channel/space teardown with injected quiescence failures.

Usage: python3 tests/driver/test_free_quarantine.py REPO OUTPUT
CPU control-flow model only; GR recovery and mapping retirement have separate
actual-method tests. This model injects a successful mapping retirement.
"""
from pathlib import Path
import os
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
source = (root / 'rust/nvhw/src/device.rs').read_text()


def method(name):
    start = source.index('fn ' + name + '(')
    brace = source.index('{', start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


harness = r'''
use std::cell::{Cell,RefCell};
#[derive(Debug)] enum GpuError { Gr(&'static str,u32) }
type Result<T> = std::result::Result<T,GpuError>;
struct Platform;
#[derive(Clone,Copy)] struct DmaBuf{size:usize,iova:u64}
impl Platform { fn log(&self,_:std::fmt::Arguments<'_>){} fn sleep_ms(&self,_:u32){}
 unsafe fn dma_free(&self,_:DmaBuf)->bool{true} }
struct Cbc;
struct Gpu<'a> {
 cbc:Option<Cbc>, l2:u32,
 p:&'a Platform, stuck:u32, current:Cell<u32>, writes:RefCell<Vec<(u32,u32)>>,
 frees:Vec<u64>, destroyed:Vec<u32>,
}
impl Gpu<'_> {
 fn mask(&self,r:u32,_:u32,v:u32){self.wr(r,v);}
 fn wr(&self,r:u32,v:u32){if r==0x2634{self.current.set(v&0xffff);}self.writes.borrow_mut().push((r,v));}
 fn rd(&self,_:u32)->u32{if self.stuck!=0 && self.current.get()==self.stuck{0x0010_0000}else{0}}
 fn engine_chid(&self,_:u32)->Option<u32>{Some(self.stuck)}
 fn vfree(&mut self,a:u64,_:u64,_:u64){self.frees.push(a);}
 fn flush_l2(&mut self)->Result<()>{assert!(!self.destroyed.is_empty());self.l2+=1;Ok(())}
}
#[derive(Clone,Copy)] struct Vmm(u32);
impl Vmm { fn destroy(self,g:&mut Gpu<'_>){g.destroyed.push(self.0);} }
struct Space{vmm:Vmm}
struct Chan{space:usize,ce:bool,error:u32,inst:u64,ctx:(u64,u64),fence:DmaBuf,kpush:DmaBuf,gpfifo:DmaBuf}
struct Gr{gr_size:u32,engine_id:u32}
const HUNG:u32=0x100;
const MAX_CHANNELS:usize=3;
fn chid(i:usize)->u32{i as u32+1}
mod gpu{
 pub fn wait(_: &super::Platform,_:&str,_:u32,f:impl FnOnce()->bool)->super::Result<()>{
  if f(){Ok(())}else{Err(super::GpuError::Gr("preempt",0))}
 }
}
struct Device<'a>{
 g:Gpu<'a>,gr:Gr,chans:[Option<Chan>;MAX_CHANNELS],spaces:[Option<Space>;2],
 power_failed:bool,suspended:bool,reset_fails:bool,runlist_fails:bool,resets:u32,runlists:u32,
}
impl Device<'_>{
 fn chan_index(&self,id:u32)->Result<usize>{let i=(id as usize).wrapping_sub(1);
  if i<MAX_CHANNELS && self.chans[i].is_some(){Ok(i)}else{Err(GpuError::Gr("bad chan",id))}}
 fn vmm(&self,s:u32)->Result<Vmm>{self.spaces.get(s as usize).and_then(|s|s.as_ref()).map(|s|s.vmm).ok_or(GpuError::Gr("bad space",s))}
 fn device_fault(&mut self,e:GpuError){let GpuError::Gr(message,code)=e;assert!(!message.is_empty());let _=code;
  self.power_failed=true;for c in self.chans.iter_mut().flatten(){c.error=0x4000_0000;}}
 fn recover(&mut self,gr:bool,ce:bool){assert_ne!(gr,ce);assert_eq!(ce,self.chans[self.g.stuck as usize-1].as_ref().unwrap().ce);self.resets+=1;if self.reset_fails{self.device_fault(GpuError::Gr("reset failed",0));}}
 fn release_gr(&mut self){}
 fn runlist_update(&mut self)->Result<()>{self.runlists+=1;if self.runlist_fails{Err(GpuError::Gr("runlist",0))}else{Ok(())}}
 fn retire_channel_mappings(&mut self,_:usize,_:u32)->Result<()>{assert!(!self.power_failed);Ok(())}
 CHAN
 SPACE
}
fn make(p:&Platform,ce:bool)->Device<'_>{let dma=DmaBuf{size:4096,iova:0x100000};Device{
 g:Gpu{cbc:if ce{Some(Cbc)}else{None},l2:0,p,stuck:0,current:Cell::new(0),writes:RefCell::new(Vec::new()),frees:Vec::new(),destroyed:Vec::new()},
 gr:Gr{gr_size:4096,engine_id:0},chans:[Some(Chan{space:0,ce,error:0,inst:4096,ctx:(8192,12288),fence:dma,kpush:dma,gpfifo:dma}),
 Some(Chan{space:1,ce,error:0,inst:16384,ctx:(20480,24576),fence:dma,kpush:dma,gpfifo:dma}),None],
 spaces:[Some(Space{vmm:Vmm(0)}),Some(Space{vmm:Vmm(1)})],power_failed:false,suspended:false,
 reset_fails:false,runlist_fails:false,resets:0,runlists:0}}
fn main(){
 let p=Platform;let mut cases=0;
 for ce in [false,true]{
 for through_space in [false,true]{
  for mode in 0..9{
   let mut d=make(&p,ce);
   if [1,2,3,4].contains(&mode){d.g.stuck=1;}
   if [1,3].contains(&mode){d.reset_fails=true;}
   if [3,4].contains(&mode){d.chans[0].as_mut().unwrap().error=7;}
   if mode==5{d.runlist_fails=true;}
   if mode==6{d.power_failed=true;}
   if mode==7{d.suspended=true;}
   let failed=[1,3,5,6,7,8].contains(&mode);
   let result=if through_space{d.space_free(if mode==8{99}else{0})}else{d.chan_free(if mode==8{99}else{1})};
   assert_eq!(result.is_err(),failed,"space={through_space} mode={mode}");
   assert!(d.chans[1].is_some() && d.spaces[1].is_some());
   if failed{
    assert!(d.chans[0].is_some() && d.spaces[0].is_some());
    assert!(d.g.frees.is_empty() && d.g.destroyed.is_empty());
    if [1,3,5].contains(&mode){
     assert!(d.power_failed && d.chans[0].as_ref().unwrap().error==0x4000_0000);
     let n=d.g.writes.borrow().len();
     assert!(d.chan_free(1).is_err() && d.space_free(0).is_err());
     assert_eq!(n,d.g.writes.borrow().len());
    }
    if mode>=6{assert!(d.g.writes.borrow().is_empty());}
   }else{
    assert!(d.chans[0].is_none());assert_eq!(d.g.frees,vec![4096,8192,12288]);
    assert_eq!(d.g.destroyed,if through_space{vec![0]}else{vec![]});
    assert_eq!(d.spaces[0].is_none(),through_space);
    assert_eq!(d.g.l2,u32::from(ce&&through_space),"compressed lines of a destroyed space");
    assert_eq!(d.resets,if mode==2 || mode==4{1}else{0});
   }
   cases+=1;
  }
 }
 // Partial teardown: first channel is safe, second fails. Never destroy their VMM.
 let mut d=make(&p,ce);d.chans[1].as_mut().unwrap().space=0;d.g.stuck=2;d.reset_fails=true;
 assert!(d.space_free(0).is_err());assert!(d.chans[0].is_none() && d.chans[1].is_some());
 assert_eq!(d.g.frees,vec![4096,8192,12288]);assert!(d.spaces[0].is_some() && d.g.destroyed.is_empty());
 cases+=1;
 }
 println!("PASS {cases} actual channel/space teardown cases: normal/reset cleanup, failed reset/runlist/offline/suspend quarantine, killed-channel timeout and partial-space failure");
}
'''.replace('\n CHAN\n', '\n '+'\n'.join(map(method, ['chan_free', 'preempt', 'kill_hung', 'is_ce']))+'\n').replace('\n SPACE\n', '\n '+method('space_free')+'\n')
(output / 'free.rs').write_text(harness)
subprocess.run([os.environ.get('RUSTC', 'rustc'), '--edition=2024', '-Dwarnings', '-Copt-level=1',
                str(output / 'free.rs'), '-o', str(output / 'free')], check=True)
subprocess.run([str(output / 'free')], check=True, timeout=10)
