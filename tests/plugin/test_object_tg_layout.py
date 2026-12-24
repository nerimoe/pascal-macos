"""Translate captured object AIR and check actual Workgroup array lengths.
Usage: python3 test_object_tg_layout.py TRANSLATOR_DYLIB OBJECT_AIR OUTPUT
Pure translation only; no Metal device, command queue or GPU dispatch.
"""
from pathlib import Path
import ctypes,struct,hashlib,json
import sys
p,air,o=map(Path,sys.argv[1:]);o.mkdir(parents=True,exist_ok=True)
print('translator sha256',hashlib.sha256(p.read_bytes()).hexdigest())
print('AIR sha256',hashlib.sha256(air.read_bytes()).hexdigest())
a=air.read_bytes()
l=ctypes.CDLL(str(p));l.nvmtl_translate_set_threadgroup_lengths.argtypes=[ctypes.POINTER(ctypes.c_uint32),ctypes.c_uint32];l.nvmtl_translate.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.POINTER(ctypes.c_void_p),ctypes.POINTER(ctypes.c_size_t),ctypes.c_char_p,ctypes.c_size_t];l.nvmtl_translate_free.argtypes=[ctypes.c_void_p,ctypes.c_size_t]
for case,n in enumerate([0,8,640,1024,32,0]):
 lens=(ctypes.c_uint32*2)(n*4,n*16);l.nvmtl_translate_set_threadgroup_lengths(lens,2)
 spv=ctypes.c_void_p();size=ctypes.c_size_t();err=ctypes.create_string_buffer(4096)
 rc=l.nvmtl_translate(a,b'kernel',ctypes.byref(spv),ctypes.byref(size),err,len(err));assert rc==0,(n,err.value)
 raw=ctypes.string_at(spv,size.value);l.nvmtl_translate_free(spv,size);(o/f'{case}-{n}.spv').write_bytes(raw)
 assert len(raw)%4==0
 words=struct.unpack('<'+'I'*(len(raw)//4),raw);assert words[0]==0x07230203
 i=5;defs={};const={};variables=[]
 while i<len(words):
  count=words[i]>>16;op=words[i]&65535;assert count>0 and i+count<=len(words);b=words[i+1:i+count]
  if op in [21,22,23,28,30,32]:defs[b[0]]=(op,b[1:])
  if op==43:const[b[1]]=b[2]
  if op==59 and b[2]==4:variables.append(b[0])
  i+=count
 def sizeof(t):
  op,b=defs[t]
  if op in [21,22]:return b[0]//8
  if op==23:return sizeof(b[0])*b[1]
  raise ValueError((t,defs[t]))
 arrays=[]
 for t in variables:
  op,b=defs[t];assert op==32;op,b=defs[b[1]]
  if op==28:arrays.append((sizeof(b[0]),const[b[1]]))
  else:raise ValueError((op,b))
 arrays.sort();print(n,arrays,flush=True);assert arrays==[(4,n or 512),(16,n or 512)]
print('PASS 6 actual translator cases: default/reset 512 elements mask small probe; requested 8/640/1024/32 lengths carried into SPIR-V; CPU translation only')
