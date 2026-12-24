"""Candidate 0030 CPU model; no GPU submission.
Usage: python3 test_object_indirect_status.py NULLMOTH_SOURCE OUTPUT
"""
from pathlib import Path
import ast,re,subprocess,sys
root,out=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'plugin/nvmtl_object_indirect.h').read_text();literal=s.split('static const char kNVMTLObjectIndirectMSL[] =',1)[1].split(';\n#endif',1)[0]
msl=''.join(ast.literal_eval(t) for t in re.findall(r'"(?:[^"\\]|\\.)*"',literal));(out/'object-indirect.metal').write_text(msl)
kernel=msl.split('using namespace metal;\n',1)[1].replace('kernel void','void').replace('device ','');kernel=re.sub(r'\[\[buffer\(\d+\)\]\]','',kernel)
original=Path(__file__).with_name('test_object_indirect_header.py').read_text()
# Reuse its independent 128-bit product oracle and capacity/overflow checks.
harness=original.split("harness=r'''",1)[1].split("'''.replace",1)[0].replace('HEADER','"'+str(root/'plugin/nvmtl_object_indirect.h')+'"').replace('\nKERNEL\n','\n'+kernel+'\n')
harness=harness.replace('  object_indirect_header(g,h);','  uint status[3]={0x12345678,UINT32_MAX,0x87654321};\n  object_indirect_header(g,h,status+1);')
harness=harness.replace('  assert(h[0]==0', '  assert(status[0]==0x12345678 && status[2]==0x87654321);\n  assert(status[1]==((product && product>capacity)?1u:0u));\n  assert(h[0]==0')
for name,body in [('actual',harness),('always-success',harness.replace('status[0]=(x && y && z && !n)?1:0;', 'status[0]=0;')),('missing-status',harness.replace('status[0]=(x && y && z && !n)?1:0;', '(void)status;'))]:
 p=out/(name+'.cpp');p.write_text(body);binary=out/name
 subprocess.run(['xcrun','clang++','-std=c++20','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',str(p),'-o',str(binary)],check=True)
 result=subprocess.run([str(binary)],text=True,capture_output=True,timeout=10);(out/(name+'.txt')).write_text(result.stdout+result.stderr)
 if name=='actual':result.check_returncode();print(result.stdout,end='')
 else:assert result.returncode!=0 and 'Assertion failed' in result.stderr,(name,result);print('PASS compiled wrong status rejected:',name)
s=(root/'plugin/NVMTLLibraryLoad.m').read_text();start=s.index('NSError *nvmtl_object_indirect_error(');end=s.index('\n}\n',start)+3;function=s[start:end]
objc=r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <assert.h>
typedef struct { void *map; size_t size; } nvk_buffer;
@interface NVMTLBuffer:NSObject { @public nvk_buffer _b; } @end
@implementation NVMTLBuffer @end
@interface NVMTLObjectIndirectStatus:NVMTLBuffer @end
@implementation NVMTLObjectIndirectStatus @end
FUNCTION
int main(){@autoreleasepool{
 uint32_t word=0;
 NVMTLObjectIndirectStatus *good=[NVMTLObjectIndirectStatus new];good->_b=(nvk_buffer){&word,4};
 NVMTLBuffer *ordinary=[NVMTLBuffer new];ordinary->_b=(nvk_buffer){NULL,0};
 assert(!nvmtl_object_indirect_error(@[]));
 assert(!nvmtl_object_indirect_error(@[ordinary,[NSObject new],good]));
 for(unsigned code=1;code<4;code++){
  word=code;NSError *error=nvmtl_object_indirect_error(@[ordinary,good]);
  assert([error.domain isEqualToString:MTLCommandBufferErrorDomain]);
  assert(error.code==(code==1?MTLCommandBufferErrorOutOfMemory:MTLCommandBufferErrorInternal));
 }
 word=UINT32_MAX;assert(nvmtl_object_indirect_error(@[good]).code==MTLCommandBufferErrorInternal);
 word=0;good->_b.size=3;assert(nvmtl_object_indirect_error(@[good]).code==MTLCommandBufferErrorInternal);
 good->_b.size=4;good->_b.map=NULL;assert(nvmtl_object_indirect_error(@[good]).code==MTLCommandBufferErrorInternal);
 good->_b.map=&word;
 uint32_t badWord=1;NVMTLObjectIndirectStatus *bad=[NVMTLObjectIndirectStatus new];bad->_b=(nvk_buffer){&badWord,4};
 assert(nvmtl_object_indirect_error(@[good,bad]).code==MTLCommandBufferErrorOutOfMemory);
 assert(nvmtl_object_indirect_error(@[bad,good]).code==MTLCommandBufferErrorOutOfMemory);
 puts("PASS actual Objective-C status classifier: normal resources/empty/success, overflow, unknown, pending, short/null mapping and mixed lists; CPU only");
}return 0;}
'''.replace('FUNCTION',function)
for name,body in [('classifier',objc),('ignore-overflow',objc.replace('if (!code) continue;', 'if (code <= 1) continue;')),('accept-pending',objc.replace('if (!code) continue;', 'if (!code || code == UINT32_MAX) continue;'))]:
 p=out/(name+'.m');p.write_text(body);binary=out/name
 subprocess.run(['xcrun','clang','-fobjc-arc','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined',str(p),'-framework','Foundation','-framework','Metal','-o',str(binary)],check=True)
 result=subprocess.run([str(binary)],text=True,capture_output=True,timeout=10);(out/(name+'.txt')).write_text(result.stdout+result.stderr)
 if name=='classifier':result.check_returncode();print(result.stdout,end='')
 else:assert result.returncode!=0 and 'Assertion failed' in result.stderr,(name,result);print('PASS compiled classifier fault rejected:',name)
print('CPU tests do not establish actual submission/event ordering, memory visibility or GPU results.')
