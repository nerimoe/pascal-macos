"""Compile the actual object-indirect header kernel as a CPU boundary model.
Usage: python3 tests/plugin/test_object_indirect_header.py NULLMOTH_SOURCE OUTPUT
For plugin sources before patch 0030; test_object_indirect_status.py reuses these checks for the current one.
No Metal translation or GPU execution. Also saves the exact MSL for compile checks.
"""
from pathlib import Path
import ast
import re
import subprocess
import sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
header=root/'plugin/nvmtl_object_indirect.h'
s=header.read_text();literal=s.split('static const char kNVMTLObjectIndirectMSL[] =',1)[1].split(';\n#endif',1)[0]
msl=''.join(ast.literal_eval(t) for t in re.findall(r'"(?:[^"\\]|\\.)*"',literal))
(out/'object-indirect.metal').write_text(msl)
kernel=msl.split('using namespace metal;\n',1)[1].replace('kernel void','void').replace('device ','')
kernel=re.sub(r'\[\[buffer\(\d+\)\]\]','',kernel)
harness=r'''
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include HEADER
using uint=uint32_t;
KERNEL
int main(){
 assert(kNVMTLObjectIndirectMSL[0]=='#');
 assert(nvmtl_object_indirect_capacity(64,32,1,128)==16384);
 assert(!nvmtl_object_indirect_capacity(32,32,1,128));
 assert(!nvmtl_object_indirect_capacity(1u<<27,32,1,128));
 assert(!nvmtl_object_indirect_capacity(64,0,1,128));
 assert(!nvmtl_object_indirect_capacity(64,32,0,128));
 assert(!nvmtl_object_indirect_capacity(64,32,1,0));
 assert(!nvmtl_object_indirect_capacity(64,UINT32_MAX,UINT32_MAX,UINT32_MAX));
 auto cap=nvmtl_object_indirect_capacity(64,32,1024,4096);
 assert(cap && cap<16384 && 64+uint64_t(cap)*(32+uint64_t(1024)*4096)<=(128u<<20));
 assert(64+uint64_t(cap+1)*(32+uint64_t(1024)*4096)>(128u<<20));
 const uint grids[][3]={{0,1,1},{1,0,1},{1,1,0},{1,1,1},{4,1,1},{2,3,4},
 {16384,1,1},{16385,1,1},{UINT32_MAX,1,1},{65536,65536,1},{1,UINT32_MAX,UINT32_MAX}};
 unsigned cases=0;
 for(uint capacity:{0u,1u,24u,16384u,UINT32_MAX})for(const auto &g:grids){
  std::array<uint,13> storage;storage.fill(0xa5a5a5a5);uint *h=storage.data()+1;h[3]=capacity;
  object_indirect_header(g,h);
  uint n=0;
  // Reference uses 128-bit arithmetic, independent of the shader's checked division.
  __uint128_t product=__uint128_t(g[0])*g[1]*g[2];
  if(product && product<=capacity)n=uint(product);
  assert(h[0]==0 && h[1]==n && h[2]==1 && h[3]==0);
  assert(h[4]==0 && h[5]==n && h[6]==0 && h[7]==0);
  assert(h[8]==(n?g[0]:0) && h[9]==(n?g[1]:1) && h[10]==(n?g[2]:1));
  assert(storage.front()==0xa5a5a5a5 && storage.back()==0xa5a5a5a5);++cases;
 }
 printf("PASS actual object indirect scratch capacity and %u header-kernel cases: 3D/zero/overflow/budget bounds; CPU model only\n",cases);
}
'''.replace('HEADER','"'+str(header)+'"').replace('\nKERNEL\n','\n'+kernel+'\n')
(out/'header.cpp').write_text(harness)
subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',str(out/'header.cpp'),'-o',str(out/'header')],check=True)
subprocess.run([str(out/'header')],check=True,timeout=10)
