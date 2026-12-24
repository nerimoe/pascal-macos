"""Run the actual GR context writer against shared and separate fake VMMs.
Usage: python3 test_channel_context_va.py REPO OUTPUT
CPU model only; no MMIO, FECS, scheduling or hardware context switching.
"""
from pathlib import Path
import os
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'rust/nvhw/src/gr.rs').read_text();a=s.index('    pub fn channel_ctx<');b=s.index('\n    pub fn dump<',a)
harness=r'''
use std::collections::BTreeMap;
use std::marker::PhantomData;
#[derive(Debug)]enum GpuError{Gr(&'static str,u32)}
type Result<T>=std::result::Result<T,GpuError>;
trait Platform{}struct Test;impl Platform for Test{}
#[derive(Clone,Copy)]struct Golden;
impl Golden{fn rd32(self,o:usize)->u32{0x47520000 ^ o as u32}}
struct Gpu<'a,P:Platform+?Sized>{next:u64,writes:BTreeMap<u64,u32>,maps:BTreeMap<(u32,u64),(u64,u64)>,rebindings:u32,_p:PhantomData<&'a P>}
impl<P:Platform+?Sized> Gpu<'_,P>{
 fn valloc(&mut self,n:u64,align:u64)->Result<u64>{assert!(n>0&&n%4096==0&&align==4096);let p=self.next;self.next+=n;Ok(p)}
 fn vfree(&mut self,_:u64,_:u64,_:u64){}
 fn vwr(&mut self,a:u64,v:u32){self.writes.insert(a,v);}
 fn context_pa(&self,space:u32,inst:u64)->u64{
  let va=u64::from(self.writes[&(inst+0x210)]&!7)|(u64::from(self.writes[&(inst+0x214)])<<32);
  self.maps[&(space,va)].0
 }
}
struct Vmm(u32);
impl Vmm{fn map_flags<P:Platform+?Sized>(&self,g:&mut Gpu<'_,P>,va:u64,pa:u64,n:u64,sys:bool,privileged:bool)->Result<()>{
 assert!(!sys&&privileged&&va%4096==0&&pa%4096==0&&n%4096==0);
 if g.maps.insert((self.0,va),(pa,n)).is_some(){g.rebindings+=1;}Ok(())
}}
struct Gr{golden:Option<Golden>,mmio:[(u32,u32);2],mmio_nr:usize,gr_size:u32}
#[allow(dead_code)]const VA_MMIO:u64=0xf002000000;
#[allow(dead_code)]const VA_CTX:u64=0xf003000000;
impl Gr{METHOD}
fn main(){
 let mut g=Gpu::<Test>{next:0x100000,writes:BTreeMap::new(),maps:BTreeMap::new(),rebindings:0,_p:PhantomData};
 let mut gr=Gr{golden:Some(Golden),mmio:[(0x404000,0x12345678),(0x405000,0xa5a55a5a)],mmio_nr:2,gr_size:0x2080};
 let mut records=Vec::new();
 for (space,slot) in [(0u32,0u64),(0,1),(0,126),(1,0)]{
  let base=0xf010000000+slot*0x1000000;let inst=0x800000+records.len() as u64*4096;
  let (mmio,ctx)=gr.channel_ctx(&mut g,&Vmm(space),inst,base+0x300000,base+0x400000).unwrap();
  records.push((space,slot,inst,mmio,ctx));
 }
 // Check after all writes: a second channel must not remap the first context.
 for (space,slot,inst,mmio,ctx) in records{
  let base=0xf010000000+slot*0x1000000;
  assert_eq!(g.context_pa(space,inst),ctx,"context mapping alias in space {space}, slot {slot}");
  assert_eq!(g.maps[&(space,base+0x300000)],(mmio,4096));
  assert_eq!(g.maps[&(space,base+0x400000)],(ctx,0x3000));
  let mmio_va=u64::from(g.writes[&(ctx+0x14)])|(u64::from(g.writes[&(ctx+0x18)])<<32);
  assert_eq!(mmio_va,base+0x300000);assert_eq!(g.writes[&(ctx+0x10)],2);
  assert_eq!(g.writes[&mmio],0x404000);assert_eq!(g.writes[&(mmio+4)],0x12345678);
  assert_eq!(g.writes[&(mmio+8)],0x405000);assert_eq!(g.writes[&(mmio+12)],0xa5a55a5a);
  for o in (0..gr.gr_size).step_by(4){
   if ![0x10,0x14,0x18,0x1c,0x20,0x28,0x2c,0xf4,0xf8].contains(&o){assert_eq!(g.writes[&(ctx+u64::from(o))],Golden.rd32(o as usize));}
  }
  assert!(base+0x400000+0x3000<=base+0x1000000&&base+0x1000000<(1u64<<40));
 }
 assert_eq!(g.rebindings,0);assert_eq!(g.maps.len(),8);
 let before=(g.next,g.writes.len(),g.maps.len());gr.golden=None;
 let Err(GpuError::Gr(message,code))=gr.channel_ctx(&mut g,&Vmm(0),0,0,0)else{panic!("missing golden context accepted")};
 assert_eq!((message,code),("no golden context",0));assert_eq!((g.next,g.writes.len(),g.maps.len()),before);
 println!("PASS 4 actual GR context writes: shared-space channels keep distinct instance/context/MMIO pointers, maximum slot below 40 bits, separate spaces isolated, rounded mapping, golden image preserved, missing golden rejected; CPU model only");
}
'''.replace('METHOD',s[a:b])
(out/'context.rs').write_text(harness)
subprocess.run([os.environ.get('RUSTC','rustc'),'--edition=2024','-Dwarnings',str(out/'context.rs'),'-o',str(out/'context')],check=True)
subprocess.run([str(out/'context')],check=True,timeout=10)
