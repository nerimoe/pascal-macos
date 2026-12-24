// 32-bit integer multiplies (low, high, multiply-add, by constants) and conditional loads, checked against the CPU.
//   clang -fobjc-arc -O2 -o intmul intmul.m -framework Metal -framework Foundation
#import <Metal/Metal.h>
static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
"kernel void k(device const uint4 *in [[buffer(0)]], device uint *out [[buffer(1)]], constant uint &n [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
" uint4 v=in[i]; device uint *o=out+i*12u;\n"
" o[0]=v.x*v.y; o[1]=mulhi(v.x,v.y); o[2]=v.x*v.y+v.z; o[3]=uint(mulhi(int(v.x),int(v.y)));\n"
" o[4]=v.x*528u; o[5]=v.x*0x12345678u+v.z; o[6]=v.x*0xffff0000u; o[7]=uint((ulong(v.x)*ulong(v.y)+v.z)>>7);\n"
" o[8]=v.x/max(v.y,1u); o[9]=v.x%max(v.w>>16,1u);\n"
" uint a=0u, b=7u; if (i>0u) { a=in[i-1].x; if (a&1u) a+=in[i-1].y; } uint j=v.w; if (j<n) b=in[j].z; o[10]=a; o[11]=b; }\n";
int main(void) { @autoreleasepool {
  id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"MX250"]) d = x;
  NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithSource:src options:nil error:&e];
  id<MTLComputePipelineState> p = l ? [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:&e] : nil;
  if (!p) { printf("RESULT FAIL: %s\n", e.description.UTF8String); return 1; }
  const uint32_t n = 1 << 16, edge[] = {0,1,2,0xffff,0x10000,0x10001,0x7fffffff,0x80000000,0xffffffff,0xfffe0001};
  id<MTLBuffer> in = [d newBufferWithLength:n * 16 options:0], out = [d newBufferWithLength:n * 48 options:0];
  uint32_t *v = in.contents, *o = out.contents;
  for (uint32_t i = 0; i < n * 4; i++) v[i] = arc4random_uniform(4) ? arc4random() >> arc4random_uniform(20) : edge[arc4random_uniform(10)];
  id<MTLCommandQueue> q = [d newCommandQueue]; id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
  [c setComputePipelineState:p]; [c setBuffer:in offset:0 atIndex:0]; [c setBuffer:out offset:0 atIndex:1]; [c setBytes:&n length:4 atIndex:2];
  [c dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [c endEncoding]; [cb commit]; [cb waitUntilCompleted];
  unsigned bad[12] = {0}, total = 0;
  for (uint32_t i = 0; i < n; i++) { uint32_t x = v[i*4], y = v[i*4+1], z = v[i*4+2], w = v[i*4+3], a = 0;
    if (i) { a = v[i*4-4]; if (a & 1) a += v[i*4-3]; }
    const uint32_t r[12] = { x*y, (uint32_t)(((uint64_t)x*y)>>32), x*y+z, (uint32_t)(((int64_t)(int32_t)x*(int32_t)y)>>32), x*528u, x*0x12345678u+z, x*0xffff0000u,
      (uint32_t)(((uint64_t)x*y+z)>>7), x/(y?y:1), x%((w>>16)?(w>>16):1), a, w < n ? v[w*4+2] : 7 };
    for (int k = 0; k < 12; k++) if (o[i*12+k] != r[k]) { if (!bad[k]++) printf("case %d: x %08x y %08x z %08x w %08x got %08x want %08x\n", k, x, y, z, w, o[i*12+k], r[k]); total++; } }
  printf("RESULT %s: %u wrong of %u values\n", total || cb.error ? "FAIL" : "PASS", total, n * 12); return total != 0;
} }
