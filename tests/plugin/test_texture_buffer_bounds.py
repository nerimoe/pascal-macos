"""Check actual constructor/backend range guards without a Vulkan device.

Usage: python3 test_texture_buffer_bounds.py NULLMOTH_SOURCE NEW_OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=False)
(output / 'RESULT').write_text('FAIL\n')
source = (root / 'plugin/NVMTLObjects.m').read_text()
start = source.index('static NVMTLTexture *nvmtl_texbuf_make(')
constructor = source[start:source.index('\n@implementation NVMTLBuffer', start)]
source = (root / 'plugin/nvmtl_vk.c').read_text()
start = source.index('int nvmtl_vk_texel_view_create(')
# Exercise the real rejection prefix; accepted Vulkan calls are CPU stubs.
backend = source[start:source.index('    static PFN_vkGetPhysicalDeviceFormatProperties', start)]
backend += '    *alias=(void *)1; *view=(void *)2; if(storage_ok)*storage_ok=storage; accepted++; return 0;\n}\n'
harness = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
typedef struct { void *buf,*mem; size_t size,moff; } nvk_buffer;
typedef struct { uint32_t w,h,fmt,bpp,mtl_type,mips,layers,samples; } nvk_image;
typedef void nvk_queue;
static unsigned initialized,accepted;
static uint32_t texel_bytes=4;
#define nvlog(...) ((void)0)
static int nvmtl_vk_texel_on(void) { initialized++; return 1; }
BACKEND
@interface NVMTLBuffer:NSObject {
@public nvk_buffer _b; BOOL _texSeen;
}
- (MTLResourceOptions)resourceOptions;
@end
@implementation NVMTLBuffer
- (MTLResourceOptions)resourceOptions { return MTLResourceStorageModeShared; }
@end
@interface NVMTLTexture:NSObject {
@public void *_tbAlias,*_tbView; BOOL _tbStorage,_stex; nvk_image _i; nvk_queue *_q;
MTLPixelFormat _fmt; NSUInteger _mips,_backOff,_backBPR; MTLTextureUsage _usage;
MTLResourceOptions _ropt; NVMTLBuffer *_backBuf;
}
@end
@implementation NVMTLTexture
@end
int nvmtl_pixfmt_public(MTLPixelFormat f,uint32_t *v,uint32_t *b,int *a) { *v=1;*b=texel_bytes;*a=0;return 0; }
nvk_queue *nvmtl_device_queue(void) { return NULL; }
CONSTRUCTOR
int main(void) { @autoreleasepool {
    NVMTLBuffer *b=[NVMTLBuffer new]; b->_b.buf=b->_b.mem=(void *)1;
    MTLTextureDescriptor *d=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint
        width:64 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
    // Multiplication wraps to 256 bytes; a truncated 64-texel texture is wrong.
    b->_b.size=1024; d.width=SIZE_MAX/4+65; initialized=accepted=0;
    assert(!nvmtl_texbuf_make(b,d,0) && !initialized && !accepted);
    unsigned rejected=1,valid=0;
    const struct { size_t size,off,width; uint32_t bpp; } bad[]={
        {SIZE_MAX,0,(size_t)UINT32_MAX+1,1},{1024,1025,1,4},
        {1024,SIZE_MAX-63,64,4},{1024,256,193,4},{0,0,1,1},
        {1024,1024,0,4},{1024,1024,1,4},{1024,0,1,0}
    };
    for(unsigned i=0;i<sizeof bad/sizeof *bad;i++) {
        b->_b.size=bad[i].size; d.width=bad[i].width; texel_bytes=bad[i].bpp; initialized=accepted=0;
        assert(!nvmtl_texbuf_make(b,d,bad[i].off) && !initialized && !accepted); rejected++;
    }
    for(unsigned bytes=1;bytes<=16;bytes*=4) for(unsigned shifted=0;shifted<2;shifted++) {
        b->_b.size=4096; d.width=64; texel_bytes=bytes; initialized=accepted=0;
        NVMTLTexture *t=nvmtl_texbuf_make(b,d,shifted?256:0);
        assert(t && initialized==1 && accepted==1 && t->_i.w==64 && t->_i.bpp==bytes);
        assert(t->_backBuf==b && t->_backOff==(shifted?256:0) && t->_backBPR==64*bytes); valid++;
    }
    b->_b.size=SIZE_MAX; d.width=UINT32_MAX; texel_bytes=1; initialized=accepted=0;
    assert(nvmtl_texbuf_make(b,d,0) && initialized==1 && accepted==1); valid++;
    const size_t sizes[]={0,1024,SIZE_MAX},offsets[]={0,1,1024,1025,SIZE_MAX-255,SIZE_MAX},ranges[]={0,1,256,1024,SIZE_MAX-255,SIZE_MAX};
    unsigned checks=0;
    for(unsigned s=0;s<3;s++) for(unsigned o=0;o<6;o++) for(unsigned n=0;n<6;n++) {
        b->_b.size=sizes[s]; void *alias=(void *)9,*view=(void *)9;int storage=-1; initialized=accepted=0;
        BOOL ok=ranges[n] && offsets[o]<=sizes[s] && ranges[n]<=sizes[s]-offsets[o];
        int rc=nvmtl_vk_texel_view_create(&b->_b,offsets[o],ranges[n],1,1,&alias,&view,&storage);
        assert((rc==0)==ok && accepted==(unsigned)ok && initialized==1);
        assert(ok ? alias==(void *)1 && view==(void *)2 && storage==1 : !alias && !view && !storage); checks++;
    }
    assert(rejected==9 && valid==7 && checks==108);
    printf("PASS actual range guards: %u constructor rejections, %u valid constructors, %u backend boundaries\n",rejected,valid,checks);
    return 0;
} }
'''
variants = {'actual': (constructor, backend)}
if 'd.width > UINT32_MAX ||' in constructor:
    variants['dropped-width-limit'] = (constructor.replace('d.width > UINT32_MAX ||', ''), backend)
    variants['wrapped-constructor'] = (constructor.replace(
        'offset > b->_b.size || d.width > (b->_b.size - offset) / bpp',
        'offset + d.width * bpp > b->_b.size'), backend)
if 'offset > b->size || range > b->size - offset' in backend:
    variants['wrapped-backend'] = (constructor, backend.replace(
        'offset > b->size || range > b->size - offset', 'offset + range > b->size'))
for name, (ctor, guard) in variants.items():
    path = output / (name + '.m')
    path.write_text(harness.replace('CONSTRUCTOR', ctor).replace('BACKEND', guard))
    binary = output / name
    with (output / (name + '.build.txt')).open('w') as log:
        subprocess.run(['xcrun','clang','-arch','x86_64','-fobjc-arc','-O1','-fsanitize=address,undefined',str(path),
                        '-framework','Foundation','-framework','Metal','-o',str(binary)],stdout=log,stderr=subprocess.STDOUT,check=True)
    with (output / (name + '.run.txt')).open('w') as log:
        result = subprocess.run([str(binary)],stdout=log,stderr=subprocess.STDOUT,timeout=60)
    (output / (name + '.exit.txt')).write_text(str(result.returncode)+'\n')
    if name == 'actual': assert result.returncode == 0, 'actual range validation failed'
    else: assert result.returncode != 0, name + ' mutation escaped'
(output / 'RESULT').write_text('PASS\n')
print('PASS 124 actual constructor/backend range scenarios and three rejected compiling mutations')
