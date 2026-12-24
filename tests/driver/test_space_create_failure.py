"""Actual VMM constructor/global mapping/client-space methods with partial failures.
CPU ownership model only, not hardware MMU fault injection.
Usage: python3 test_space_create_failure.py REPO OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root, out = map(Path, sys.argv[1:])
out.mkdir(parents=True, exist_ok=True)

def method(file, name):
    source = (root / file).read_text()
    start = source.index('fn ' + name)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]

new = method('rust/nvhw/src/device.rs', 'space_new(')
harness = r'''
#![allow(dead_code)]
use std::cell::{Cell,RefCell};
#[derive(Clone,Copy,Debug)]enum GpuError{Gr(&'static str,u32),OutOfVram}
type Result<T>=std::result::Result<T,GpuError>;
struct State{allocs:Cell<u32>,fail_alloc:Cell<bool>,maps:Cell<u32>,fail_map:Cell<u32>,live:RefCell<Vec<u64>>,masks:Cell<u32>}
impl State{fn new()->Self{Self{allocs:Cell::new(0),fail_alloc:Cell::new(false),maps:Cell::new(0),fail_map:Cell::new(0),live:RefCell::new(vec![]),masks:Cell::new(0)}}}
trait Platform{fn state(&self)->&State;fn log(&self,_:std::fmt::Arguments<'_>) {}}
struct Test(State);impl Platform for Test{fn state(&self)->&State{&self.0}}
struct Gpu<'a,P:Platform+?Sized>{p:&'a P}
impl<P:Platform+?Sized> Gpu<'_,P>{
 fn valloc(&mut self,n:u64,a:u64)->Result<u64>{assert_eq!((n,a),(4096,4096));let s=self.p.state();s.allocs.set(s.allocs.get()+1);if s.fail_alloc.get(){return Err(GpuError::OutOfVram)}let pa=u64::from(s.allocs.get())*4096;s.live.borrow_mut().push(pa);Ok(pa)}
 fn mask(&self,r:u32,m:u32,v:u32){assert_eq!((r,m,v),(0x2630,0x24,0x24));let s=self.p.state();s.masks.set(s.masks.get()+1);}
}
#[derive(Clone,Copy)]struct Vmm{pdb:u64,hub_only:bool}
impl Vmm{
 NEW_VMM
 fn map_flags<P:Platform+?Sized>(&self,g:&mut Gpu<'_,P>,_:u64,_:u64,n:u64,sys:bool,privileged:bool)->Result<()>{
  assert!(!self.hub_only&&!sys&&privileged&&n>0);let s=g.p.state();assert!(s.live.borrow().contains(&self.pdb));
  let i=s.maps.get()+1;s.maps.set(i);g.valloc(4096,4096)?;
  if s.fail_map.get()==i{Err(GpuError::Gr("partial page table or invalidate",i))}else{Ok(())}
 }
}
const VA_PAGEPOOL:u64=1;const VA_BUNDLE:u64=2;const VA_ATTRIB:u64=3;const PAGEPOOL_SIZE:u64=4096;const BUNDLE_SIZE:u64=4096;
struct Gr{runlist:u32,pagepool:u64,bundle:u64,attrib:u64,attrib_size:u64}
impl Gr{MAP_BUFFERS}
#[derive(Clone,Copy)]struct Space{vmm:Vmm}
struct Chan{error:u32}
struct Device<'a,P:Platform+?Sized>{g:Gpu<'a,P>,gr:Gr,spaces:[Option<Space>;3],chans:[Option<Chan>;2],ce:Option<(u8,Option<u8>)>,power_failed:bool,suspended:bool}
impl<P:Platform+?Sized> Device<'_,P>{SPACE_NEW
 DEVICE_FAULT
 RUNLIST_BITS
}
fn make(p:&Test)->Device<'_,Test>{Device{g:Gpu{p},gr:Gr{runlist:2,pagepool:10,bundle:20,attrib:30,attrib_size:4097},spaces:[None;3],chans:[Some(Chan{error:0}),None],ce:Some((5,None)),power_failed:false,suspended:false}}
fn main(){let mut cases=0;
 // An allocation failure has no PDB to publish, changes no slot and can be retried.
 {let p=Test(State::new());let mut d=make(&p);p.0.fail_alloc.set(true);assert!(d.space_new().is_err());assert!(d.spaces.iter().all(Option::is_none)&&!d.power_failed);assert_eq!(p.0.maps.get(),0);assert!(p.0.live.borrow().is_empty());p.0.fail_alloc.set(false);assert_eq!(d.space_new().unwrap(),0);cases+=1;}
 // Each failure occurs after page-table work. Retain the exact PDB, latch all
 // old channels and reject another allocation without reusing the failed slot.
 for failed in 1..=3{let p=Test(State::new());let mut d=make(&p);assert_eq!(d.space_new().unwrap(),0);let old=d.spaces[0].unwrap().vmm.pdb;
  let before=p.0.allocs.get();p.0.maps.set(0);p.0.fail_map.set(failed);assert!(d.space_new().is_err());assert!(d.power_failed&&!d.suspended);assert_eq!(p.0.maps.get(),failed);assert_eq!(p.0.masks.get(),1);
  assert_eq!(d.spaces[0].unwrap().vmm.pdb,old);assert_eq!(d.spaces[1].unwrap().vmm.pdb,u64::from(before+1)*4096);assert!(d.spaces[2].is_none());assert_eq!(d.chans[0].as_ref().unwrap().error,0x40000000);
  let allocs=p.0.allocs.get();let live=p.0.live.borrow().clone();assert!(d.space_new().is_err());assert_eq!(p.0.allocs.get(),allocs);assert_eq!(*p.0.live.borrow(),live);cases+=1;
 }
 for mode in 0..3{let p=Test(State::new());let mut d=make(&p);if mode==0{d.power_failed=true}else if mode==1{d.suspended=true}else{d.spaces=[Some(Space{vmm:Vmm{pdb:0x9000,hub_only:false}});3]};assert!(d.space_new().is_err());assert_eq!(p.0.allocs.get(),0);assert_eq!(p.0.maps.get(),0);cases+=1;}
 {let p=Test(State::new());let mut d=make(&p);assert_eq!(d.space_new().unwrap(),0);assert_eq!(d.space_new().unwrap(),1);assert!(d.spaces[2].is_none());assert_ne!(d.spaces[0].unwrap().vmm.pdb,d.spaces[1].unwrap().vmm.pdb);assert!(!d.power_failed&&p.0.masks.get()==0);assert_eq!(p.0.maps.get(),6);cases+=1;}
 println!("PASS {cases} actual space/VMM/global-buffer scenarios: root OOM retry, three partial mapping failures retain ownership/offline, three precondition guards, two independent successful spaces; CPU-only");
}
'''.replace('NEW_VMM', method('rust/nvhw/src/gpu.rs', 'new<P: Platform + ?Sized>(g: &mut Gpu'))
harness = harness.replace('MAP_BUFFERS', method('rust/nvhw/src/gr.rs', 'map_buffers<')).replace('DEVICE_FAULT', method('rust/nvhw/src/device.rs', 'device_fault(')).replace('RUNLIST_BITS', method('rust/nvhw/src/device.rs', 'runlist_bits('))
variants = {'fixed':new,
    'orphan-pdb':new.replace('self.device_fault(e);', 'self.spaces[i] = None; self.device_fault(e);'),
    'no-fault-latch':new.replace('self.device_fault(e);', 'let _ = e;'),
    'no-offline-guard':new.replace('if self.power_failed || self.suspended { return Err(GpuError::Gr("new space on offline device", 0)); }', '')}
for name, source in variants.items():
    path = out / (name + '.rs'); path.write_text(harness.replace('SPACE_NEW', source))
    binary = out / name
    subprocess.run(['rustc', '--edition=2021', str(path), '-o', str(binary)], check=True)
    result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
    (out / (name + '.txt')).write_text(result.stdout + result.stderr)
    assert (result.returncode == 0) == (name == 'fixed'), name
    print(result.stdout.strip() if name == 'fixed' else f'PASS compiling mutation {name} rejected by runtime assertions')
