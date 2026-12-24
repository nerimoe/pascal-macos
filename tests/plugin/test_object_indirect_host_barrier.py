"""Candidate 0030 CPU recording of its actual shader-to-host barrier.
Usage: python3 test_object_indirect_host_barrier.py NULLMOTH_SOURCE OUTPUT VULKAN_HEADERS_INCLUDE
"""
from pathlib import Path
import subprocess,sys
root,out,headers=map(Path,sys.argv[1:]);out.mkdir(parents=True,exist_ok=True)
s=(root/'plugin/nvmtl_vk.c').read_text();start=s.index('void nvmtl_vk_cmd_shader_to_host(');end=s.index('\n}\n',start)+3;function=s[start:end]
harness='''#include <vulkan/vulkan.h>
#include <assert.h>
#include <stdio.h>
typedef struct { VkCommandBuffer cb; } nvk_cmdbuf;
static unsigned calls;
static void record(VkCommandBuffer cb, VkPipelineStageFlags src, VkPipelineStageFlags dst,
 VkDependencyFlags deps, uint32_t count,const VkMemoryBarrier *mb,uint32_t nbuf,const VkBufferMemoryBarrier *buf,
 uint32_t nimg,const VkImageMemoryBarrier *img) {
 assert(cb==(VkCommandBuffer)(uintptr_t)7 && src==VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT && dst==VK_PIPELINE_STAGE_HOST_BIT);
 assert(!deps && count==1 && mb && !nbuf && !buf && !nimg && !img);
 assert(mb->sType==VK_STRUCTURE_TYPE_MEMORY_BARRIER && !mb->pNext);
 assert(mb->srcAccessMask==VK_ACCESS_SHADER_WRITE_BIT && mb->dstAccessMask==VK_ACCESS_HOST_READ_BIT);++calls;
}
#define pvkCmdPipelineBarrier record
FUNCTION
int main(void){nvk_cmdbuf c={(VkCommandBuffer)(uintptr_t)7};nvmtl_vk_cmd_shader_to_host(&c);assert(calls==1);puts("PASS actual shader-to-host barrier scopes and access masks; CPU call recording only");}
'''.replace('FUNCTION',function)
for name,body in [('host-barrier',harness),('wrong-destination-stage',harness.replace('c->cb, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_HOST_BIT,','c->cb, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,')),('wrong-destination-access',harness.replace('VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_HOST_READ_BIT };','VK_ACCESS_SHADER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT };'))]:
 p=out/(name+'.c');p.write_text(body);binary=out/name
 subprocess.run(['xcrun','clang','-std=c11','-O1','-g','-Wall','-Wextra','-Werror','-fsanitize=address,undefined','-I'+str(headers),str(p),'-o',str(binary)],check=True)
 result=subprocess.run([str(binary)],text=True,capture_output=True,timeout=10);(out/(name+'.txt')).write_text(result.stdout+result.stderr)
 if name=='host-barrier':result.check_returncode();print(result.stdout,end='')
 else:assert result.returncode!=0 and 'Assertion failed' in result.stderr,(name,result);print('PASS compiled barrier fault rejected:',name)
