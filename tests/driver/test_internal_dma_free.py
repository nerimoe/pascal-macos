"""Compile the actual IOKit internal DMA-free callback with resource accounting.
Usage: python3 tests/driver/test_internal_dma_free.py REPO OUTPUT
ASan/UBSan CPU model only; IOKit/IOMMU operations are injected, not executed.
"""
from pathlib import Path
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'kext/PascalGPU/PascalGPU.cpp').read_text()
a=s.index('bool PascalGPU::cbDmaFree(');b=s.index('\n}\n',a)+3;method=s[a:b]
harness=r'''
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <vector>
#include <array>
using UInt64=uint64_t;using UInt32=uint32_t;using IOReturn=int;
constexpr int kIOReturnSuccess=0,kIOReturnError=1;
struct Counts{int refs=0,clears=0,completes=0,mdDead=0,dmaDead=0;bool clearFail=false,detachOnFail=false,completeFail=false,genFail=false,shortSegment=false;};
struct Obj{int refs=1;virtual ~Obj()=default;void retain(){assert(refs>0);++refs;}void release(){assert(refs>0);if(!--refs)delete this;}};
struct IOMemoryDescriptor:Obj{virtual void *getBytesNoCopy()=0;virtual uint64_t getLength()=0;};
struct IOBufferMemoryDescriptor:IOMemoryDescriptor{
 Counts &c;std::array<uint8_t,8192> bytes={};uint64_t len;bool prepared=true;
 IOBufferMemoryDescriptor(Counts &c,uint64_t n):c(c),len(n){c.refs=1;}
 ~IOBufferMemoryDescriptor(){++c.mdDead;}
 void *getBytesNoCopy()override{return bytes.data();}uint64_t getLength()override{return len;}
 int complete(){++c.completes;assert(prepared);if(c.completeFail)return kIOReturnError;prepared=false;return kIOReturnSuccess;}
};
struct IODMACommand:Obj{
 struct Segment64{uint64_t fIOVMAddr=0,fLength=0;};
 Counts &c;IOBufferMemoryDescriptor *md;uint64_t bus;
 IODMACommand(Counts &c,IOBufferMemoryDescriptor *m,uint64_t b):c(c),md(m),bus(b){md->retain();}
 ~IODMACommand(){if(md)md->release();++c.dmaDead;}
 const IOMemoryDescriptor *getMemoryDescriptor()const{return md;}
 int gen64IOVMSegments(UInt64 *off,Segment64 *s,UInt32 *n){assert(md);if(c.genFail)return kIOReturnError;*off=md->len;s->fIOVMAddr=bus;s->fLength=md->len;*n=c.shortSegment?2:1;return kIOReturnSuccess;}
 int clearMemoryDescriptor(){++c.clears;if(!c.clearFail||c.detachOnFail){md->release();md=nullptr;}return c.clearFail?kIOReturnError:kIOReturnSuccess;}
};
#define OSDynamicCast(T,p) dynamic_cast<T *>(p)
struct OSArray{std::vector<Obj *> values;unsigned getCount()const{return unsigned(values.size());}Obj *getObject(unsigned i){return values.at(i);}
 void setObject(Obj *p){p->retain();values.push_back(p);}void removeObject(unsigned i){Obj *p=values.at(i);values.erase(values.begin()+i);p->release();}
 ~OSArray(){for(auto p:values)p->release();}};
struct PascalGPU{OSArray *fDma=nullptr;uint64_t fDmaBytes=0;unsigned publishes=0;
 void setProperty(const char *,uint64_t,unsigned){++publishes;}
 static bool cbDmaFree(void *,uint8_t *,uint64_t,uint64_t);
};
METHOD
int main(){
 for(int mode=0;mode<14;++mode){
  Counts target,other;OSArray array;PascalGPU gpu{&array,12288,0};
  if(mode==13){auto *unrelated=new Obj;array.setObject(unrelated);unrelated->release();}
  auto *m=new IOBufferMemoryDescriptor(target,4096);auto *d=new IODMACommand(target,m,0x12345000);array.setObject(d);d->release();m->release();
  auto *foreign=new IOBufferMemoryDescriptor(other,8192);auto *fd=new IODMACommand(other,foreign,0x56789000);array.setObject(fd);fd->release();foreign->release();
  uint8_t *cpu=static_cast<uint8_t *>(m->getBytesNoCopy());uint64_t bus=0x12345000,size=4096;
  if(mode==1)cpu++;
  if(mode==2)size=8192;
  if(mode==3)bus++;
  if(mode==4)target.genFail=true;
  if(mode==5)target.shortSegment=true;
  if(mode==6)target.clearFail=true;
  if(mode==7){target.clearFail=true;target.detachOnFail=true;}
  if(mode==8)target.completeFail=true;
  if(mode==9)gpu.fDma=nullptr;
  if(mode==10)cpu=nullptr;
  if(mode==11)size=0;
  bool success=PascalGPU::cbDmaFree(&gpu,cpu,bus,size);
  assert(success==(mode==0||mode==12||mode==13));
  if(success){
   assert(target.mdDead==1&&target.dmaDead==1&&target.clears==1&&target.completes==1);
   assert(array.getCount()==(mode==13?2:1)&&gpu.fDmaBytes==8192&&gpu.publishes==2);
   if(mode==12){assert(!PascalGPU::cbDmaFree(&gpu,cpu,bus,size));assert(gpu.publishes==2);}
  }else{
   assert(!target.mdDead&&!target.dmaDead&&array.getCount()==2&&gpu.fDmaBytes==12288&&!gpu.publishes);
   assert(target.clears==((mode>=6&&mode<=8)?1:0));
   assert(target.completes==(mode==8?1:0));
   // A failed clear may already detach its descriptor; the callback's retained
   // reference must still protect the backing memory. Model-only cold cleanup:
   if(mode>=6&&mode<=8)m->release();
  }
  assert(!other.mdDead&&!other.dmaDead&&!other.clears&&!other.completes);
 }
 puts("PASS 14 actual internal DMA callback cases: exact allocation identity, short/failed mapping, clear/complete failure retention including partial detach, balanced successful release, foreign-buffer protection and no double free; ASan/UBSan CPU model only");
}
'''.replace('\nMETHOD\n','\n'+method+'\n')
(out/'dma.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',str(out/'dma.cpp'),'-o',str(out/'dma')],check=True)
subprocess.run([str(out/'dma')],check=True,timeout=10)
