#!/usr/bin/env python3
"""Compile the real Pascal submit/unbind/free functions against a controlled kernel."""
import argparse
from pathlib import Path
import subprocess
import tempfile


def function(source, name):
    at = source.index('\n' + name + '(')
    start = source.rfind('\n', 0, at) + 1
    if source[:start].endswith('static '):
        raise AssertionError('unexpected function declaration')
    if source[source.rfind('\n', 0, start - 1) + 1:start].strip() == 'static':
        start = source.rfind('\n', 0, start - 1) + 1
    opening = source.index('{', at)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


STUBS = r'''
#include <assert.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
typedef int VkResult;
enum {VK_SUCCESS=0, VK_TIMEOUT=2, VK_ERROR_DEVICE_LOST=-4, VK_ERROR_UNKNOWN=-13};
enum {PGPU_SEL_EXEC,PGPU_SEL_VM_UNBIND,PGPU_SEL_CHAN_FREE};
typedef pthread_mutex_t simple_mtx_t;
#define simple_mtx_lock pthread_mutex_lock
#define simple_mtx_unlock pthread_mutex_unlock
#define FREE free
#define unlikely(x) (x)
#define p_atomic_read(p) (*(p))
#define p_atomic_dec(p) (--*(p))
struct vk_object_base {int unused;};
struct nvkmd_dev {int unused;};
struct nvkmd_pascal_chan;
struct list_head {struct nvkmd_pascal_chan *first;};
struct nvkmd_pascal_dev {struct nvkmd_dev base; simple_mtx_t submit_mutex,chans_mutex; struct list_head chans; uint32_t live_vas;};
struct nvkmd_pascal_chan {struct nvkmd_pascal_chan *next; struct nvkmd_pascal_dev *dev; uint32_t id; uint64_t submitted,completed; bool retired,error;};
struct nvkmd_ctx {struct nvkmd_dev *dev;};
struct nvkmd_pascal_exec_ctx {struct nvkmd_ctx base; struct nvkmd_pascal_chan *chan; struct {uint32_t count,chan;} req; void *init_push;};
struct nvkmd_va {struct nvkmd_dev *dev; uint64_t addr,size_B; int flags;};
struct nvkmd_pascal_va {struct nvkmd_va base; uint64_t guard_B;};
struct pgpu_exec_out {uint64_t seq;};
struct pgpu_handle {uint32_t handle;};
struct pgpu_vm_unbind {uint64_t va,size;};
#define nvkmd_pascal_dev(p) ((struct nvkmd_pascal_dev *)(p))
#define nvkmd_pascal_exec_ctx(p) ((struct nvkmd_pascal_exec_ctx *)(p))
#define nvkmd_pascal_va(p) ((struct nvkmd_pascal_va *)(p))
#define list_for_each_entry(type,var,head,link) for(type *var=(head)->first;var;var=var->next)
static struct nvkmd_pascal_dev dev;
static struct nvkmd_pascal_chan chan;
static uint64_t gpu_submitted,gpu_completed;
static int wait_result,wait_calls,unbind_calls,exec_error,last_unbind_kr,heap_frees;
static bool inject_race,check_publication;
static bool locked(void) {
 int rc=pthread_mutex_trylock(&dev.submit_mutex);
 if(rc==0){pthread_mutex_unlock(&dev.submit_mutex);return false;}
 assert(rc==EBUSY);return true;
}
static void atomic_max_u64(uint64_t *p,uint64_t value) {
 if(check_publication)assert(locked());
 if(*p<value)*p=value;
}
static void set_atomic_bool(bool *p,bool value){assert(locked());*p=value;}
#define p_atomic_set(p,v) set_atomic_bool(p,v)
static int pgpu_trace_enabled(void){return 0;}
static VkResult vk_error(void *obj,VkResult result){return result;}
#define vk_errorf(obj,result,...) (result)
static VkResult nvkmd_pascal_kr_to_vk(int kr,VkResult result){return result;}
static void free_heap_addr(struct nvkmd_pascal_dev *d,int flags,uint64_t addr,uint64_t size){heap_frees++;}
static VkResult nvkmd_pascal_exec_ctx_sync(struct nvkmd_ctx *c,void *obj){return VK_SUCCESS;}
static void nvkmd_mem_unref(void *p){assert(!p);}
static int nvkmd_pascal_call(struct nvkmd_pascal_dev *d,int op,const void *in,size_t is,void *out,size_t os) {
 if(op==PGPU_SEL_EXEC){
  if(check_publication)assert(locked());
  if(exec_error)return exec_error;
  ((struct pgpu_exec_out *)out)->seq=++gpu_submitted;return 0;
 }
 if(op==PGPU_SEL_VM_UNBIND){unbind_calls++;last_unbind_kr=gpu_submitted>gpu_completed?95:0;return last_unbind_kr;}
 assert(op==PGPU_SEL_CHAN_FREE && locked());return 0;
}
static VkResult exec_ctx_submit(struct nvkmd_pascal_exec_ctx *,struct vk_object_base *,uint64_t *);
static VkResult nvkmd_pascal_dev_drain(struct nvkmd_pascal_dev *);
static VkResult nvkmd_pascal_chan_wait(struct nvkmd_pascal_chan *c,uint64_t seq,uint32_t ms) {
 wait_calls++;
 if(wait_result!=VK_SUCCESS)return wait_result;
 if(inject_race && !locked()){
  inject_race=false;
  struct nvkmd_pascal_exec_ctx other={.base.dev=&dev.base,.chan=&chan,.req.count=1};
  assert(exec_ctx_submit(&other,NULL,NULL)==VK_SUCCESS);
 }
 gpu_completed=seq;c->completed=seq;return VK_SUCCESS;
}
'''

MAIN = r'''
static void reset(void) {
 chan=(struct nvkmd_pascal_chan){.dev=&dev,.id=1,.submitted=1};dev.chans.first=&chan;
 gpu_submitted=1;gpu_completed=0;wait_result=VK_SUCCESS;wait_calls=unbind_calls=exec_error=last_unbind_kr=heap_frees=0;
 inject_race=check_publication=false;
}
static void free_va(void) {
 struct nvkmd_pascal_va *va=calloc(1,sizeof(*va));assert(va);
 va->base.dev=&dev.base;va->base.addr=0x10000;va->base.size_B=4096;
 dev.live_vas=5;nvkmd_pascal_va_free(&va->base);assert(dev.live_vas==4);
}
int main(void) {
 pthread_mutex_init(&dev.submit_mutex,NULL);pthread_mutex_init(&dev.chans_mutex,NULL);
 reset();inject_race=true;free_va();
 if(last_unbind_kr){fprintf(stderr,"REPRODUCED: submission between drain and unbind returned Busy\n");return 1;}
 assert(wait_calls==1 && unbind_calls==1 && heap_frees==1 && !locked());
 reset();check_publication=true;
 struct nvkmd_pascal_exec_ctx ctx={.base.dev=&dev.base,.chan=&chan,.req.count=1};uint64_t seq=0;
 assert(exec_ctx_submit(&ctx,NULL,&seq)==VK_SUCCESS && seq==2 && chan.submitted==2 && !locked());
 exec_error=95;assert(exec_ctx_submit(&ctx,NULL,NULL)==VK_ERROR_DEVICE_LOST && !locked());
 reset();wait_result=VK_TIMEOUT;free_va();assert(wait_calls==30 && unbind_calls==0 && heap_frees==0 && !locked());
 reset();wait_result=VK_ERROR_DEVICE_LOST;free_va();assert(wait_calls==1 && unbind_calls==0 && heap_frees==0 && !locked());
 reset();assert(nvkmd_pascal_vm_unbind(&dev,NULL,0x10000,4096)==VK_SUCCESS && wait_calls==1 && !locked());
 reset();struct nvkmd_pascal_exec_ctx *closing=calloc(1,sizeof(*closing));assert(closing);
 closing->base.dev=&dev.base;closing->chan=&chan;nvkmd_pascal_exec_ctx_destroy(&closing->base);assert(chan.retired && !locked());
 // An upload queue that was never used has no channel to free.
 reset();closing=calloc(1,sizeof(*closing));assert(closing);closing->base.dev=&dev.base;nvkmd_pascal_exec_ctx_destroy(&closing->base);assert(!chan.retired && !locked());
 pthread_mutex_destroy(&dev.chans_mutex);pthread_mutex_destroy(&dev.submit_mutex);
 puts("PASS: real functions exclude drain/submit race, publish atomically, propagate timeout/loss, unlock on errors and retire channels under the same lock");
}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path, help='directory containing Pascal backend sources')
    args = parser.parse_args()
    va = (args.source / 'nvkmd_pascal_va.c').read_text()
    ctx = (args.source / 'nvkmd_pascal_ctx.c').read_text()
    stubs = STUBS
    if function(va, 'nvkmd_pascal_dev_drain').startswith('static void'):
        stubs = stubs.replace('static VkResult nvkmd_pascal_dev_drain(', 'static void nvkmd_pascal_dev_drain(')
    pieces = [stubs]
    for source, names in ((ctx, ('exec_ctx_submit', 'nvkmd_pascal_exec_ctx_destroy')),
                          (va, ('nvkmd_pascal_dev_drain', 'nvkmd_pascal_vm_unbind', 'nvkmd_pascal_va_free'))):
        pieces.extend(function(source, name) for name in names)
    with tempfile.TemporaryDirectory(prefix='pascal-unbind-test-') as tmp:
        root = Path(tmp)
        (root / 'test.c').write_text('\n'.join(pieces) + '\n' + MAIN)
        subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-parameter',
                        '-pthread', str(root / 'test.c'), '-o', str(root / 'test')], check=True)
        subprocess.run([str(root / 'test')], check=True, timeout=10)


if __name__ == '__main__':
    main()
