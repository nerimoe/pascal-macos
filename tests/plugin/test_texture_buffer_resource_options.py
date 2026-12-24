"""Exercise the actual texture-buffer constructor with a CPU-only Vulkan stub.

Usage: python3 test_texture_buffer_resource_options.py NULLMOTH_SOURCE NEW_OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=False)
(output / 'RESULT').write_text('FAIL\n')
source = (root / 'plugin/NVMTLObjects.m').read_text()
start = source.index('static NVMTLTexture *nvmtl_texbuf_make(')
method = source[start:source.index('\n@implementation NVMTLBuffer', start)]
harness = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
typedef struct { size_t size; } nvk_buffer;
typedef struct { uint32_t w,h,fmt,bpp,mtl_type,mips,layers,samples; } nvk_image;
typedef void nvk_queue;
#define nvlog(...) ((void)0)
@interface NVMTLBuffer:NSObject {
@public nvk_buffer _b; BOOL _texSeen; MTLResourceOptions opts;
}
- (MTLResourceOptions)resourceOptions;
@end
@implementation NVMTLBuffer
- (MTLResourceOptions)resourceOptions { return opts; }
@end
@interface NVMTLTexture:NSObject {
@public void *_tbAlias,*_tbView; BOOL _tbStorage,_stex; nvk_image _i; nvk_queue *_q;
MTLPixelFormat _fmt; NSUInteger _mips,_backOff,_backBPR; MTLTextureUsage _usage;
MTLResourceOptions _ropt; NVMTLBuffer *_backBuf;
}
@end
@implementation NVMTLTexture
@end
int nvmtl_pixfmt_public(MTLPixelFormat f,uint32_t *v,uint32_t *b,int *a) { *v=1;*b=4;*a=0;return 0; }
nvk_queue *nvmtl_device_queue(void) { return NULL; }
static int nvmtl_vk_texel_view_create(nvk_buffer *b,size_t off,size_t len,uint32_t f,int w,void **a,void **v,int *st) {
    assert(off<=b->size && len<=b->size-off);*a=(void *)1;*v=(void *)2;*st=w;return 0;
}
METHOD
int main(void) { @autoreleasepool {
    unsigned cases=0;
    for(unsigned storage=0;storage<3;storage++) for(unsigned cache=0;cache<2;cache++)
    for(unsigned hazard=0;hazard<3;hazard++) for(unsigned shifted=0;shifted<2;shifted++) {
        NVMTLBuffer *b=[NVMTLBuffer new];b->_b.size=1024;
        b->opts=((MTLResourceOptions)storage<<MTLResourceStorageModeShift)|cache|
            ((MTLResourceOptions)hazard<<MTLResourceHazardTrackingModeShift);
        MTLTextureDescriptor *d=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint
            width:64 resourceOptions:b->opts usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
        NVMTLTexture *t=nvmtl_texbuf_make(b,d,shifted?256:0);
        assert(t && t->_ropt==b.resourceOptions);
        assert(t->_backBuf==b && t->_backOff==(shifted?256:0) && t->_backBPR==256);
        assert(t->_i.w==64 && t->_i.bpp==4 && t->_i.mtl_type==9 && t->_tbStorage && b->_texSeen);
        cases++;
    }
    assert(cases==36);printf("PASS actual texture-buffer constructor: %u storage/cache/hazard/offset cases\n",cases);
    return 0;
} }
'''
variants = {'actual': method}
if 't->_ropt = b.resourceOptions;' in method:
    variants['dropped-options'] = method.replace('t->_ropt = b.resourceOptions;', '')
    variants['dropped-storage'] = method.replace('t->_ropt = b.resourceOptions;', 't->_ropt = b.resourceOptions & ~((MTLResourceOptions)0xf << MTLResourceStorageModeShift);')
for name, body in variants.items():
    path = output / (name + '.m');path.write_text(harness.replace('METHOD', body))
    binary = output / name
    with (output / (name + '.build.txt')).open('w') as log:
        subprocess.run(['xcrun','clang','-arch','x86_64','-fobjc-arc','-O1','-fsanitize=address,undefined',str(path),
                        '-framework','Foundation','-framework','Metal','-o',str(binary)],stdout=log,stderr=subprocess.STDOUT,check=True)
    with (output / (name + '.run.txt')).open('w') as log:
        result = subprocess.run([str(binary)],stdout=log,stderr=subprocess.STDOUT,timeout=60)
    (output / (name + '.exit.txt')).write_text(str(result.returncode)+'\n')
    if name=='actual':assert result.returncode==0,'actual texture-buffer resource options lost'
    else:assert result.returncode!=0,name+' mutation escaped'
(output / 'RESULT').write_text('PASS\n')
print('PASS actual constructor resource inheritance, 36 cases and two compiling rejected mutations')
