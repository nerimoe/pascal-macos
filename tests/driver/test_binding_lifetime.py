"""Compile actual C++ binding/free methods with the actual Rust interval FFI.
Usage: python3 tests/driver/test_binding_lifetime.py REPO OUTPUT
ASan/UBSan CPU model only; MMIO, IOKit mappings and fence service are injected.
"""
from pathlib import Path
import os
import re
import subprocess
import sys

root, out = map(Path, sys.argv[1:]); out.mkdir(parents=True, exist_ok=True)
source = (root / 'kext/PascalGPU/PascalGPU.cpp').read_text()
def method(s, signature):
    a = s.index(signature); b = s.index('{', a); e = b + 1; depth = 1
    while depth:
        depth += (s[e] == '{') - (s[e] == '}'); e += 1
    return s[a:e]

device = (root / 'rust/nvhw/src/device.rs').read_text()
gr = (root / 'rust/nvhw/src/gr.rs').read_text()
ffi = (root / 'rust/pascal-gpu-ffi/src/lib.rs').read_text()
rust = r'''
pub mod device { DEVICE_CONST }
pub mod gr { GR_CONST }
#[path = "BINDINGS"] pub mod bindings;
mod nvhw { pub use crate::bindings; }
const PG_BAD_ARGS:i32=-1; const PG_ERR:i32=-3;
#[unsafe(no_mangle)] FFI
'''.replace('DEVICE_CONST', re.search(r'pub const USER_VA_START:.*?;', device)[0]).replace(
    'GR_CONST', re.search(r'pub const KERNEL_VA_BASE:.*?;', gr)[0]).replace(
    'BINDINGS', str(root / 'rust/nvhw/src/bindings.rs')).replace(
    'FFI', method(ffi, 'pub unsafe extern "C" fn pgpu_bindings_replace('))
(out / 'bindings.rs').write_text(rust)
rustc = os.environ.get('RUSTC', 'rustc')
subprocess.run([rustc, '--edition=2024', '-Dwarnings', '--crate-type=cdylib', str(out / 'bindings.rs'), '-o', str(out / 'libbindings.dylib')], check=True)

harness = r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <vector>
#include "pascal_gpu_uapi.h"
#include "pascal_gpu_ffi.h"
using UInt64=uint64_t;using UInt32=uint32_t;using IOReturn=int;
constexpr int kIOReturnSuccess=0,kIOReturnBadArgument=1,kIOReturnNotReady=2,kIOReturnError=3,
 kIOReturnBusy=4,kIOReturnNoMemory=5,kIOReturnNoResources=6;
struct IOLock{bool held=false;};
void IOLockLock(IOLock *l){assert(!l->held);l->held=true;}
void IOLockUnlock(IOLock *l){assert(l->held);l->held=false;}
int failAlloc=0;std::map<void *,size_t> arrays;
void *IOMallocZero(size_t n){if(failAlloc&&!--failAlloc)return nullptr;void *p=std::calloc(1,n);assert(p);assert(arrays.emplace(p,n).second);return p;}
void IOFree(void *p,size_t n){assert(p&&arrays.at(p)==n);arrays.erase(p);std::free(p);}
int clears=0,completes=0,mdReleases=0,dmaReleases=0,vramFrees=0;
struct IOBufferMemoryDescriptor{
 int complete(){++completes;return kIOReturnSuccess;}void release(){++mdReleases;}
};
int genCalls=0,failGen=0;
using IOMemoryDescriptor=IOBufferMemoryDescriptor;
struct IODMACommand{
 struct Segment64{uint64_t fIOVMAddr,fLength;};
 int gen64IOVMSegments(UInt64 *pos,Segment64 *seg,UInt32 *n){
  assert(*n==1);++genCalls;if(failGen==genCalls)return kIOReturnError;
  seg->fIOVMAddr=0x10000000+*pos;seg->fLength=4096;*pos+=4096;return kIOReturnSuccess;
 }
 int clearMemoryDescriptor(){++clears;return kIOReturnSuccess;}void release(){++dmaReleases;}
};
struct PascalGPU{
 IOLock mutex;bool awake=true;int failures=0;
 bool lockAwake(){if(!awake)return false;IOLockLock(&mutex);return true;}
 IOLock *lock(){return &mutex;}
 void runtimeFailedLocked(){assert(mutex.held);awake=false;++failures;}
};
PascalGPU *gpu;int idle=1,idleChecks=0,mapCalls=0,unbindCalls=0,flushCalls=0;
int failMap=0;bool failFlush=false,failUnbind=false;std::map<uint64_t,uint64_t> ptes;
int pgpu_space_idle(uint32_t s){assert(s==3&&gpu->mutex.held);++idleChecks;return idle;}
int pgpu_bind_pages(uint32_t s,uint64_t va,const uint64_t *p,size_t n,bool sys,uint8_t){
 assert(s==3&&gpu->mutex.held&&sys);++mapCalls;
 // Inject failure after writing a PTE: the old ledger cannot describe the result.
 for(size_t i=0;i<n;++i){ptes[va+4096*i]=p[i];if(failMap==mapCalls)return PG_ERR;}
 return PG_OK;
}
int pgpu_bind_vram(uint32_t s,uint64_t va,uint64_t addr,uint64_t n,uint8_t){
 assert(s==3&&gpu->mutex.held);++mapCalls;
 for(uint64_t o=0;o<n;o+=4096){ptes[va+o]=addr+o;if(failMap==mapCalls)return PG_ERR;}
 return PG_OK;
}
int pgpu_bind_done(uint32_t s){assert(s==3&&gpu->mutex.held);++flushCalls;return failFlush?PG_ERR:PG_OK;}
int pgpu_unbind(uint32_t s,uint64_t va,uint64_t n){
 assert(s==3&&gpu->mutex.held);++unbindCalls;
 for(uint64_t o=0;o<n;o+=4096)ptes.erase(va+o);
 return failUnbind?PG_ERR:PG_OK;
}
void pgpu_vram_free(uint64_t,uint64_t,uint64_t){assert(gpu->mutex.held);++vramFrees;}
MEMORY
struct Args{const void *structureInput;size_t structureInputSize;};
class PascalGPUUserClient{
public:
 PascalGPU *fGPU;int32_t fSpace=3;PgMem *fMem;
 PgBinding *fBindings=nullptr,*fBindingsNext=nullptr;uint32_t fBindingCount=0,fBindingCap=0,fMemLow=1;
 explicit PascalGPUUserClient(PascalGPU &g):fGPU(&g),fMem(static_cast<PgMem *>(IOMallocZero(sizeof(PgMem)*kMaxMem))){}
 ~PascalGPUUserClient(){freeBindings();IOFree(fMem,sizeof(PgMem)*kMaxMem);}
 IOReturn prepareBindings(uint64_t,uint64_t,uint32_t,uint32_t *);
 void commitBindings(uint32_t);void freeBindings();IOReturn checkSpaceIdle();
 IOReturn doBind(const pgpu_vm_bind *);IOReturn doUnbind(const pgpu_vm_unbind *);IOReturn doMemFree(uint32_t);
 IOReturn dispatch(uint32_t selector,Args *a){
#define IN(T) (a->structureInputSize==sizeof(T)?static_cast<const T *>(a->structureInput):nullptr)
 switch(selector){CASES default:return kIOReturnBadArgument;}}
 IOReturn bind(uint32_t h,uint64_t va,uint64_t n=4096,uint64_t offset=0){
  pgpu_vm_bind b={};b.handle=h;b.va=va;b.size=n;b.mem_offset=offset;Args a{&b,sizeof b};return dispatch(PGPU_SEL_VM_BIND,&a);
 }
 IOReturn unbind(uint64_t va,uint64_t n=4096){pgpu_vm_unbind b={va,n};Args a{&b,sizeof b};return dispatch(PGPU_SEL_VM_UNBIND,&a);}
 IOReturn release(uint32_t h){pgpu_handle b={h,0};Args a{&b,sizeof b};return dispatch(PGPU_SEL_MEM_FREE,&a);}
 // A table of n one-page bindings of handle 1, starting with what is there, in buffers for cap
 void fill(uint32_t n,uint32_t cap,uint64_t from){std::vector<PgBinding> v(fBindings,fBindings+fBindingCount);freeBindings();
  size_t bytes=cap*sizeof(PgBinding);fBindings=static_cast<PgBinding *>(IOMallocZero(bytes));fBindingsNext=static_cast<PgBinding *>(IOMallocZero(bytes));fBindingCap=cap;
  for(uint32_t i=0;i<n;++i)fBindings[i]=i<v.size()?v[i]:PgBinding{from+8192*i,4096,1,0};
  fBindingCount=n;
 }
 std::vector<uint64_t> snapshot(){std::vector<uint64_t> v;for(unsigned i=0;i<fBindingCount;++i){v.push_back(fBindings[i].va);v.push_back(fBindings[i].size);v.push_back(fBindings[i].handle);}return v;}
};
METHODS
int main(){int cases=0;constexpr uint64_t base=0x100000,span=128*4096;
 for(bool sys:{false,true}){
  PascalGPU g;gpu=&g;PascalGPUUserClient c(g);IOBufferMemoryDescriptor md;IODMACommand dma;
  for(unsigned h:{1u,2u}){c.fMem[h].size=span;c.fMem[h].align=4096;c.fMem[h].vram=h*0x1000000;if(sys){c.fMem[h].md=&md;c.fMem[h].dma=&dma;}}
  idle=1;idleChecks=mapCalls=unbindCalls=flushCalls=genCalls=0;ptes.clear();clears=completes=mdReleases=dmaReleases=vramFrees=0;
  assert(c.bind(1,base,4*4096)==kIOReturnSuccess);
  assert(c.bind(1,base+8*4096)==kIOReturnSuccess); // alias
  assert(c.release(1)==kIOReturnBusy&&!clears&&!vramFrees);
  idle=0;auto original=c.snapshot();auto beforePtes=ptes;int beforeMaps=mapCalls;
  assert(c.unbind(base,4*4096)==kIOReturnBusy&&ptes==beforePtes&&c.snapshot()==original&&!unbindCalls);
  assert(c.bind(2,base+4096,4096)==kIOReturnBusy&&mapCalls==beforeMaps&&c.snapshot()==original);
  assert(c.bind(2,base+16*4096)==kIOReturnSuccess); // fresh mapping while another channel works
  idle=1;assert(c.unbind(base+4096,4096)==kIOReturnSuccess);
  assert(c.release(1)==kIOReturnBusy); // left, right and alias still own handle 1
  assert(c.bind(2,base,4*4096)==kIOReturnSuccess);
  assert(c.release(1)==kIOReturnBusy); // only the distant alias remains
  assert(c.unbind(base+8*4096)==kIOReturnSuccess);
  assert(c.release(1)==kIOReturnSuccess);
  assert(c.release(2)==kIOReturnBusy);
  assert(c.unbind(base,20*4096)==kIOReturnSuccess&&!c.fBindingCount);
  assert(c.release(2)==kIOReturnSuccess&&ptes.empty());
  assert(sys?(clears==2&&completes==2&&mdReleases==2&&dmaReleases==2):vramFrees==2);
  assert(!g.mutex.held&&!g.failures);++cases;
 }
 assert(arrays.empty());
 for(int mode=0;mode<9;++mode){
  PascalGPU g;gpu=&g;PascalGPUUserClient c(g);IOBufferMemoryDescriptor md;IODMACommand dma;
  c.fMem[1].size=span;c.fMem[1].md=&md;c.fMem[1].dma=&dma;
  idle=1;failMap=0;failFlush=failUnbind=false;genCalls=failGen=0;ptes.clear();mapCalls=unbindCalls=flushCalls=0;
  assert(c.bind(1,base)==kIOReturnSuccess);if(mode==0||mode==7)c.fill(1023,1024,base+0x10000000); // the next update has to grow the table
  auto before=c.snapshot();PgBinding *table=c.fBindings;
  if(mode==0)failAlloc=1;
  if(mode==1)g.awake=false;
  if(mode==2)idle=-3;
  if(mode==3)failMap=mapCalls+2; // first 64-page chunk succeeds, next writes then fails
  if(mode==4)failFlush=true;
  if(mode==5)failUnbind=true;
  if(mode==6)failGen=genCalls+65; // a complete chunk already published
  if(mode==7)failAlloc=2; // only the second buffer: the first must not leak
  if(mode==8)idle=PG_ERR;
  IOReturn result;
  if(mode==5||mode>=7)result=c.unbind(base);else result=c.bind(1,mode==2?base:base+2*span,span);
  assert(result==((mode==0||mode==7)?kIOReturnNoMemory:mode==1?kIOReturnNotReady:kIOReturnError));
  assert(c.snapshot()==before&&c.fBindings==table);
  bool failed=(mode>=2&&mode<=6)||mode==8;assert(g.failures==(failed?1:0)&&!g.mutex.held);
  if(failed){assert(!g.awake&&c.release(1)==kIOReturnNotReady);}
  failAlloc=0;failMap=failGen=0;failFlush=failUnbind=false;idle=1;++cases;
 }
 assert(arrays.empty());
 {
  PascalGPU g;gpu=&g;PascalGPUUserClient c(g);c.fMem[1].size=span;c.fMem[1].vram=0x1000000;
  for(auto [va,n]:std::vector<std::pair<uint64_t,uint64_t>>{{0,4096},{base,0},{base+1,4096},{0xf000000000,4096},{UINT64_MAX-4095,8192}}){
   int calls=mapCalls;assert(c.bind(1,va,n)==kIOReturnBadArgument);assert(c.unbind(va,n)==kIOReturnBadArgument);assert(mapCalls==calls&&!c.fBindingCount&&!g.failures);++cases;
  }
  // Full metadata ledger: reject an extra disjoint range before touching any PTE.
  c.fill(PG_MAX_BINDINGS,PG_MAX_BINDINGS,base);auto before=c.snapshot();int calls=mapCalls;
  assert(c.bind(1,base+8192*PG_MAX_BINDINGS)==kIOReturnNoResources);
  assert(c.snapshot()==before&&mapCalls==calls&&!g.failures);++cases;
 }
 assert(arrays.empty());
 {
  // The table grows without losing an entry.
  PascalGPU g;gpu=&g;PascalGPUUserClient c(g);c.fMem[1].size=span;c.fMem[1].vram=0x1000000;
  c.fill(1023,1024,base);auto before=c.snapshot();
  assert(c.bind(1,base+8192*2000)==kIOReturnSuccess&&c.fBindingCap==2048&&c.fBindingCount==1024);
  auto after=c.snapshot();after.resize(before.size());assert(after==before&&!g.failures);++cases;
 }
 {
  // VRAM in three pieces of two pages: a mapping that starts and ends inside a piece.
  PascalGPU g;gpu=&g;PascalGPUUserClient c(g);ptes.clear();vramFrees=0;PgMem &m=c.fMem[1];m.size=6*4096;m.align=4096;m.pieces=3;
  m.piece=static_cast<PgPiece *>(IOMallocZero(sizeof(PgPiece)*kMaxPieces));
  for(unsigned i=0;i<3;++i)m.piece[i]={0x9000000-0x1000000*i,2*4096};
  assert(c.bind(1,base,4*4096,4096)==kIOReturnSuccess);
  assert((ptes==std::map<uint64_t,uint64_t>{{base,0x9001000},{base+4096,0x8000000},{base+8192,0x8001000},{base+12288,0x7000000}}));
  assert(c.release(1)==kIOReturnBusy&&!vramFrees);
  assert(c.unbind(base,4*4096)==kIOReturnSuccess&&c.release(1)==kIOReturnSuccess);
  assert(vramFrees==3&&ptes.empty()&&!g.failures);++cases;
 }
 assert(arrays.empty());
 printf("PASS %d actual C++/Rust binding lifecycle scenarios: aliases, split/unbind/remap, busy fences, bound SYS/VRAM free, partial PTE/segment/TLB failure quarantine, metadata OOM/capacity/growth, VRAM in pieces, invalid range, exact allocation accounting; ASan/UBSan CPU model only\n",cases);
}
'''
names = ['prepareBindings', 'commitBindings', 'freeBindings', 'checkSpaceIdle', 'doBind', 'doUnbind', 'doMemFree']
methods = '\n'.join(method(source, ('void' if n in ('commitBindings', 'freeBindings') else 'IOReturn') + ' PascalGPUUserClient::' + n + '(') for n in names)
a = source.index('    case PGPU_SEL_MEM_FREE: {'); b = source.index('    case PGPU_SEL_CHAN_NEW: {', a)
memory = source[source.index('struct PgMem {'):source.index('class PascalGPUUserClient :')]
harness = harness.replace('MEMORY', memory).replace('METHODS', methods).replace('CASES', source[a:b])
(out / 'bindings.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-Wno-unused-function',
    '-fsanitize=address,undefined','-I'+str(root/'include'),'-I'+str(root/'rust/pascal-gpu-ffi/include'),
    str(out/'bindings.cpp'),'-L'+str(out),'-lbindings','-Wl,-rpath,'+str(out),'-o',str(out/'bindings')],check=True)
result = subprocess.run([str(out/'bindings')],stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=15)
(out/'run.txt').write_text(result.stdout);print(result.stdout,end='');result.check_returncode()

# Compiling controls ensure the checks detect the original unsafe decisions.
guard = '''    for (uint32_t i = 0; i < fBindingCount; ++i)
        if (fBindings[i].handle == h)
            return kIOReturnBusy; /* Unbind and flush before releasing backing memory. */'''
controls = {
    'free-bound': (guard, ''),
    'skip-idle': ('return idle ? kIOReturnSuccess : kIOReturnBusy;', 'return kIOReturnSuccess;'),
    'ignore-partial-map': ('fGPU->runtimeFailedLocked(); /* A failed chunk/flush can leave live partial PTEs. */', '/* injected omission */'),
}
for name, (before, after) in controls.items():
    assert harness.count(before) == 1
    mutated = out / (name+'.cpp'); mutated.write_text(harness.replace(before,after))
    exe = out / name
    subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-Wno-unused-function',
        '-fsanitize=address,undefined','-I'+str(root/'include'),'-I'+str(root/'rust/pascal-gpu-ffi/include'),
        str(mutated),'-L'+str(out),'-lbindings','-Wl,-rpath,'+str(out),'-o',str(exe)],check=True)
    result = subprocess.run([str(exe)],capture_output=True,text=True,timeout=10)
    (out/(name+'-run.txt')).write_text(result.stdout+result.stderr)
    assert result.returncode != 0 and 'Assertion failed' in result.stderr, name
print('PASS 3 compiling negative controls rejected at runtime: free-bound, skip-idle, ignore-partial-map')

# Actual space_idle and completed methods, including the 32-bit fence wrap rule.
idle_model = r'''
#[derive(Debug)] enum GpuError { Gr(&'static str,u32) }
type Result<T> = std::result::Result<T,GpuError>;
struct Fence(u32);impl Fence {fn rd32(&self,o:usize)->u32{assert_eq!(o,0);self.0}}
struct Chan{space:usize,error:u32,seq:u64,fence:Fence}
struct Device{power_failed:bool,suspended:bool,service_failure:bool,kill:bool,services:u32,chans:[Option<Chan>;3]}
fn chid(i:usize)->u32{i as u32+1}
impl Device{
 fn vmm(&self,s:u32)->Result<()>{if s<2{Ok(())}else{Err(GpuError::Gr("bad space",s))}}
 fn chan_index(&self,id:u32)->Result<usize>{if id>0&&id<=3&&self.chans[id as usize-1].is_some(){Ok(id as usize-1)}else{Err(GpuError::Gr("bad channel",id))}}
 fn service(&mut self){self.services+=1;if self.service_failure{self.power_failed=true;}if self.kill{self.chans[0].as_mut().unwrap().error=1;}}
 METHODS
}
fn main(){
 let mut cases=0;
 for mode in 0..11{
  let ch=|space,seq,lo|Some(Chan{space,error:0,seq,fence:Fence(lo)});
  let mut d=Device{power_failed:false,suspended:false,service_failure:false,kill:false,services:0,
   chans:[ch(0,5,5),ch(1,9,8),None]};
  if mode==1{d.chans[0].as_mut().unwrap().fence.0=4;}
  if mode==2{d.chans[0].as_mut().unwrap().error=1;}
  if mode==3{d.service_failure=true;}
  if mode==4{d.suspended=true;}
  if mode==5{d.power_failed=true;}
  if mode==6{d.kill=true;}
  if mode==7{d.chans[0]=None;}
  if mode==8{d.chans[0]=ch(0,0x1_0000_0002,0xffff_ffff);}
  if mode==9{d.chans[0]=ch(0,0x1_0000_0002,2);}
  let s=if mode==10{99}else{0};
  match d.space_idle(s){
   Ok(idle)=>assert_eq!(idle,[0,7,9].contains(&mode),"mode={mode}"),
   Err(GpuError::Gr(message,code))=>{assert!([3,4,5,10].contains(&mode));assert!(!message.is_empty());assert_eq!(code,s);}
  }
  assert_eq!(d.services,if [4,5,10].contains(&mode){0}else{1});cases+=1;
 }
 println!("PASS {cases} actual Rust idle/completed scenarios: own/foreign pending fences, killed channel, service failure, offline, empty space, invalid space, 32-bit fence wrap; CPU model only");
}
'''.replace('METHODS',method(device,'pub fn space_idle(')+'\n'+method(device,'pub fn completed('))
(out/'idle.rs').write_text(idle_model)
subprocess.run([rustc,'--edition=2024','-Dwarnings',str(out/'idle.rs'),'-o',str(out/'idle')],check=True)
result=subprocess.run([str(out/'idle')],capture_output=True,text=True,timeout=10)
(out/'idle-run.txt').write_text(result.stdout+result.stderr);print(result.stdout,end='');print(result.stderr,end='');result.check_returncode()
