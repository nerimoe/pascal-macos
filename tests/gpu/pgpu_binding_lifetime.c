/* r20 candidate only, otherwise idle VM; no deliberate GPU faults.
 * clang -arch x86_64 -std=c11 -O2 -Wall -Wextra -Werror -Iinclude \
 *   tests/gpu/pgpu_binding_lifetime.c -framework IOKit -o pgpu-binding-lifetime
 * The lifecycle phase submits no work; the reused test then checks GR and CE.
 * Pending-work rejection is forced by the CPU model, not this timing-dependent test.
 */
#define main pgpu_compute_copy_main
#include "pgpu_test.c"
#undef main

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x); exit(1); } } while (0)

static uint32_t allocate(uint32_t flags)
{
    struct pgpu_mem_new_in in = {.size=5*4096,.align=4096,.flags=flags};
    struct pgpu_mem_new_out out = {0};
    REQUIRE(call(PGPU_SEL_MEM_NEW,&in,sizeof in,&out,sizeof out)==KERN_SUCCESS);
    REQUIRE(out.handle && out.size==in.size);
    return out.handle;
}

static void bind_range(uint32_t handle,uint64_t va,uint64_t size,uint64_t offset)
{
    struct pgpu_vm_bind in = {.handle=handle,.va=va,.size=size,.mem_offset=offset};
    REQUIRE(call(PGPU_SEL_VM_BIND,&in,sizeof in,NULL,0)==KERN_SUCCESS);
}

static void unbind_range(uint64_t va,uint64_t size)
{
    struct pgpu_vm_unbind in = {.va=va,.size=size};
    REQUIRE(call(PGPU_SEL_VM_UNBIND,&in,sizeof in,NULL,0)==KERN_SUCCESS);
}

static void release(uint32_t handle,kern_return_t expected)
{
    struct pgpu_handle in = {.handle=handle};
    REQUIRE(call(PGPU_SEL_MEM_FREE,&in,sizeof in,NULL,0)==expected);
}

int main(void)
{
    setvbuf(stdout,NULL,_IONBF,0);
    io_service_t svc=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching(PGPU_SERVICE_CLASS));
    REQUIRE(svc && IOServiceOpen(svc,mach_task_self(),PGPU_UC_TYPE,&conn)==KERN_SUCCESS);
    IOObjectRelease(svc);
    const uint64_t base=0x1000000,alias=base+0x10000;
    for(unsigned round=0;round<16;++round) {
        for(unsigned vram=0;vram<2;++vram) {
            uint32_t flags=vram?PGPU_MEM_VRAM:PGPU_MEM_SYSMEM;
            uint32_t a=allocate(flags),b=allocate(flags);
            REQUIRE(a!=b);
            bind_range(a,base,4*4096,0);
            bind_range(a,alias,4096,4*4096);
            release(a,kIOReturnBusy);
            unbind_range(base+4096,4096);
            release(a,kIOReturnBusy); /* both fragments and the alias still refer to a */
            bind_range(b,base,4*4096,0);
            release(a,kIOReturnBusy); /* the distant alias remains */
            unbind_range(alias,4096);
            release(a,KERN_SUCCESS);
            uint32_t reused=allocate(flags);
            REQUIRE(reused==a);
            bind_range(reused,alias,4096,0);
            release(reused,kIOReturnBusy);
            unbind_range(alias,4096);
            release(reused,KERN_SUCCESS);
            release(b,kIOReturnBusy);
            unbind_range(base,4*4096);
            release(b,KERN_SUCCESS);
            printf("PASS round=%u memory=%s split_alias_remap_and_handle_reuse=1 busy_rejections=5\n",round,vram?"VRAM":"SYS");
        }
    }
    REQUIRE(IOServiceClose(conn)==KERN_SUCCESS);
    puts("PASS 32 memory lifecycle scenarios / 160 bound-free rejections; no GPU commands in lifecycle phase");
    REQUIRE(pgpu_compute_copy_main()==0);
    puts("PASS binding lifetime followed by checked GR compute and 513-page sys-VRAM-sys copy");
    return 0;
}
