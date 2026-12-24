"""Exercise the actual tiled-texture CPU fallback without a GPU.

Usage: python3 test_tiled_texture_copy_bounds.py NULLMOTH_SOURCE NEW_OUTPUT
"""
from pathlib import Path
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=False)
(output / 'RESULT').write_text('FAIL\n')
source = (root / 'plugin/NVMTLObjects.m').read_text()
start = source.index('- (id<MTLTexture>)newTiledTextureWithDescriptor:')
method = source[start:source.index('\n- (id<MTLTexture>)newTextureWithDescriptor:', start)]
harness = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#define nvlog(...) ((void)0)
static unsigned allocations, copies, touches;
static BOOL alias_ok, mapped=YES;
static const void *copied;
static NSUInteger copied_pitch;
static MTLRegion copied_region;
static MTLStorageMode created_storage;
@interface CopyTexture:NSObject
@end
@implementation CopyTexture
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)l withBytes:(const void *)p bytesPerRow:(NSUInteger)bpr {
    // Record the pointer, never dereference illegal test inputs.
    copies++; copied=p; copied_pitch=bpr; copied_region=r; assert(l==0);
}
@end
@interface CopyDevice:NSObject
@end
@implementation CopyDevice
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d {
    allocations++; created_storage=d.storageMode; return [CopyTexture new];
}
@end
@interface CopyBuffer:NSObject { @public struct { size_t size; } _b; unsigned char _bytes[4096]; }
@end
@implementation CopyBuffer
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)o bytesPerRow:(NSUInteger)bpr {
    return alias_ok ? (id)[CopyTexture new] : nil;
}
- (void *)contents { touches++; return mapped?_bytes:NULL; }
- (id)device { return [CopyDevice new]; }
METHOD
@end
static void reset(void) { allocations=copies=touches=0; copied=NULL; copied_pitch=0; }
int main(void) { @autoreleasepool {
    CopyBuffer *b=[CopyBuffer new]; b->_b.size=1024;
    MTLTextureDescriptor *d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:16 height:2 mipmapped:NO];
    const struct { size_t off,pitch,height; } bad[]={
        {SIZE_MAX-63,64,2}, {0,SIZE_MAX/2+1,2}, {128,SIZE_MAX/2,2},
        {1025,64,2}, {1024,64,1}, {0,513,2}, {128,512,2}, {0,0,2}
    };
    for(unsigned i=0;i<sizeof bad/sizeof *bad;i++) {
        reset();d.height=bad[i].height;
        assert(![b newTiledTextureWithDescriptor:d offset:bad[i].off bytesPerRow:bad[i].pitch]);
        assert(!allocations && !copies && touches==1);
    }
    unsigned valid=0;
    for(unsigned h=1;h<=4;h++) for(unsigned shifted=0;shifted<2;shifted++) {
        reset();d.height=h;d.storageMode=MTLStorageModePrivate;
        NSUInteger off=shifted?128:0,pitch=64;
        assert([b newTiledTextureWithDescriptor:d offset:off bytesPerRow:pitch]);
        assert(allocations==1 && copies==1 && touches==1 && copied==b->_bytes+off && copied_pitch==pitch);
        assert(copied_region.origin.x==0 && copied_region.origin.y==0 && copied_region.size.width==16 && copied_region.size.height==h);
        assert(created_storage==MTLStorageModeShared && d.storageMode==MTLStorageModePrivate);valid++;
    }
    reset();d.height=2; assert([b newTiledTextureWithDescriptor:d offset:896 bytesPerRow:64]);
    assert(allocations==1 && copies==1 && copied==b->_bytes+896);valid++;
    // Fast alias success and nil/unsupported/unmapped fallbacks retain behavior.
    reset();alias_ok=YES;
    assert([b newTiledTextureWithDescriptor:d offset:0 bytesPerRow:64]);assert(!allocations && !copies && !touches);
    reset();alias_ok=NO;assert(![b newTiledTextureWithDescriptor:nil offset:0 bytesPerRow:64]);assert(!touches);
    reset();d.textureType=MTLTextureType3D;assert(![b newTiledTextureWithDescriptor:d offset:0 bytesPerRow:64]);assert(!allocations && !copies);
    reset();d.textureType=MTLTextureType2D;mapped=NO;assert(![b newTiledTextureWithDescriptor:d offset:0 bytesPerRow:64]);assert(!allocations && !copies);
    assert(valid==9);printf("PASS actual fallback: 8 bad ranges rejected, 9 valid copies, 4 forwarding/unsupported cases\n");
} return 0; }
'''
variants = {'actual': method}
guard = 'offset > _b.size || !bpr || d.height > (_b.size - offset) / bpr'
if guard in method:
    variants['wrapped-range'] = method.replace(guard, 'offset + bpr * d.height > _b.size')
    variants['missing-offset-check'] = method.replace('offset > _b.size || ', '')
    variants['zero-pitch-accepted'] = method.replace('!bpr || d.height > (_b.size - offset) / bpr', '(bpr && d.height > (_b.size - offset) / bpr)')
for name, body in variants.items():
    path = output / (name + '.m')
    path.write_text(harness.replace('METHOD', body))
    binary = output / name
    with (output / (name + '.build.txt')).open('w') as log:
        subprocess.run(['xcrun','clang','-arch','x86_64','-fobjc-arc','-O1','-fsanitize=address,undefined',str(path),
                        '-framework','Foundation','-framework','Metal','-o',str(binary)],stdout=log,stderr=subprocess.STDOUT,check=True)
    with (output / (name + '.run.txt')).open('w') as log:
        result = subprocess.run([str(binary)],stdout=log,stderr=subprocess.STDOUT,timeout=60)
    (output / (name + '.exit.txt')).write_text(str(result.returncode)+'\n')
    if name == 'actual': assert result.returncode == 0, 'actual CPU fallback boundary check failed'
    else: assert result.returncode != 0, name + ' mutation escaped'
(output / 'RESULT').write_text('PASS\n')
print('PASS 21 actual fallback cases and three rejected compiling mutations')
