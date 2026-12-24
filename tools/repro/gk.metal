#include <metal_stdlib>
using namespace metal;
#define ARGS device const float *src [[buffer(0)]], device float *dst [[buffer(1)]], constant uint &width [[buffer(2)]], constant uint &height [[buffer(3)]], constant uint &radius [[buffer(4)]], device const float *aux [[buffer(6)]]
kernel void pressure(ARGS, uint2 p [[thread_position_in_grid]]) {
  if (p.x >= width || p.y >= height) return; uint i = p.y * width + p.x; int x = p.x, y = p.y, w = width, h = height;
  int u = w * (y == 0 ? 0 : y - 1) + x, d = min(h - 1, y + 1) * w + x, l = y * w + (x == 0 ? 0 : x - 1), r = y * w + min(w - 1, x + 1);
  dst[i] = (src[l] + src[r] + src[u] + src[d] - aux[i]) * 0.25f; }
kernel void vconv(ARGS, uint2 p [[thread_position_in_grid]]) {
  if (p.x >= width || p.y >= height) return; uint D = radius * 2 + 1; float s = 0; int y = int(p.y) - int(radius);
  for (uint k = 0; k < D; k++, y++) s += src[clamp(y, 0, int(height) - 1) * int(width) + int(p.x)] * aux[k]; dst[p.y * width + p.x] = s; }
kernel void hconv(ARGS, uint2 p [[thread_position_in_grid]]) {
  if (p.x >= width || p.y >= height) return; uint D = radius * 2 + 1; float s = 0; int x = int(p.x) - int(radius);
  for (uint k = 0; k < D; k++, x++) s += src[p.y * width + clamp(x, 0, int(width) - 1)] * aux[k]; dst[p.y * width + p.x] = s; }
kernel void blur8(ARGS, uint2 p [[thread_position_in_grid]]) { device const uchar *s = (device const uchar *)src; device uchar *o = (device uchar *)dst; int x = p.x, y = p.y, w = width, h = height, r = radius;
  if (x >= w || y >= h) return; if (x < r || y < r || x >= w - r || y >= h - r) { o[y * w + x] = s[y * w + x]; return; } int sum = 0;
  for (int j = y - r; j <= y + r; j++) for (int i = x - r; i <= x + r; i++) sum += s[j * w + i]; o[y * w + x] = sum / ((2 * r + 1) * (2 * r + 1)); }
kernel void nbody(device const float2 *pos [[buffer(0)]], device float *dst [[buffer(1)]], constant uint &n [[buffer(2)]], constant uint &height [[buffer(3)]], uint g [[threadgroup_position_in_grid]], ushort t [[thread_index_in_threadgroup]], ushort ts [[threads_per_threadgroup]]) {
  float2 me = pos[g], f = 0; float R = float(height) * 1e-4f; for (uint o = t; o < n; o += ts) { if (o == g) continue; float2 d = me - pos[o]; float q = dot(d, d); if (q < R && q > 0.0f) f += d * (0.5f / sqrt(q)); } if (t < 8) dst[g * 8 + t] = f.x + f.y; }
kernel void rotate4(ARGS, uint2 p [[thread_position_in_grid]]) { device const uchar4 *s = (device const uchar4 *)src; device uchar4 *o = (device uchar4 *)dst; if (p.x >= width || p.y >= height) return;
  float2 c = float2(width, height) * 0.5f, q = float2(p) - c; float2 u = float2(q.x * 0.995f - q.y * 0.0998f, q.x * 0.0998f + q.y * 0.995f) + c; int2 a = int2(floor(u)); float2 f = u - float2(a);
  if (a.x < 0 || a.y < 0 || a.x + 1 >= int(width) || a.y + 1 >= int(height)) { o[p.y * width + p.x] = 0; return; } uint i = a.y * width + a.x;
  float4 v = mix(mix(float4(s[i]), float4(s[i + 1]), f.x), mix(float4(s[i + width]), float4(s[i + width + 1]), f.x), f.y); o[p.y * width + p.x] = uchar4(v); }
kernel void copy4(ARGS, uint2 p [[thread_position_in_grid]]) { if (p.x >= width || p.y >= height) return; dst[p.y * width + p.x] = src[p.y * width + p.x] * 0.5f; }
