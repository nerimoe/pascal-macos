/*
 * Thin IOKit transport for the PascalGPU kext (nvkmd/pascal).
 * SPDX-License-Identifier: MIT
 */
#include "pgpu_iokit.h"
#include "pascal_gpu_uapi.h"

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>

int
pgpu_trace_enabled(void)
{
   static int cached = -1;
   if (cached < 0) {
      const char *e = getenv("PGPU_TRACE");
      cached = (e && e[0] && e[0] != '0') ? 1 : 0;
   }
   return cached;
}

enum pgpu_kr_class
pgpu_kr_class(int kr)
{
   switch (kr) {
   case KERN_SUCCESS:
      return PGPU_KR_OK;
   case kIOReturnNoMemory:
   case kIOReturnNoResources:
   case kIOReturnNoSpace:
      return PGPU_KR_NO_MEMORY;
   case kIOReturnNoDevice:
   case kIOReturnNotResponding:
   case kIOReturnNotAttached:
   case kIOReturnOffline:
   case kIOReturnAborted:
   case MACH_SEND_INVALID_DEST:
      return PGPU_KR_DEVICE_LOST;
   default:
      return PGPU_KR_OTHER;
   }
}

const char *
pgpu_sel_name(uint32_t selector)
{
   static const char *const names[PGPU_SEL_COUNT] = {
      [PGPU_SEL_INFO] = "INFO",
      [PGPU_SEL_MEM_NEW] = "MEM_NEW",
      [PGPU_SEL_MEM_FREE] = "MEM_FREE",
      [PGPU_SEL_VM_BIND] = "VM_BIND",
      [PGPU_SEL_VM_UNBIND] = "VM_UNBIND",
      [PGPU_SEL_CHAN_NEW] = "CHAN_NEW",
      [PGPU_SEL_CHAN_FREE] = "CHAN_FREE",
      [PGPU_SEL_EXEC] = "EXEC",
      [PGPU_SEL_WAIT] = "WAIT",
      [PGPU_SEL_TIME] = "TIME",
   };
   return selector < PGPU_SEL_COUNT && names[selector] ? names[selector] : "?";
}

unsigned
pgpu_enum_services(pgpu_service_t *out, unsigned max)
{
   io_iterator_t it = IO_OBJECT_NULL;
   unsigned n = 0;

   /* Through PascalAccel when it is there: sandboxed processes may open user
    * clients on IOAccelerator services only.
    */
   const char *classes[] = { PGPU_ACCEL_SERVICE_CLASS, PGPU_SERVICE_CLASS };
   const char *cls = NULL;
   for (unsigned c = 0; c < 2 && it == IO_OBJECT_NULL; c++) {
      /* IOServiceGetMatchingServices consumes the matching dictionary */
      CFMutableDictionaryRef match = IOServiceMatching(classes[c]);
      if (match == NULL)
         continue;
      kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &it);
      if (kr != KERN_SUCCESS) {
         if (pgpu_trace_enabled())
            fprintf(stderr, "pgpu: IOServiceGetMatchingServices(%s) kr 0x%x\n",
                    classes[c], kr);
         it = IO_OBJECT_NULL;
         continue;
      }
      io_service_t probe = IOIteratorNext(it);
      if (probe == IO_OBJECT_NULL) {
         IOObjectRelease(it);
         it = IO_OBJECT_NULL;
         continue;
      }
      IOObjectRelease(probe);
      IOIteratorReset(it);
      cls = classes[c];
   }
   if (it == IO_OBJECT_NULL)
      return 0;

   io_service_t s;
   while ((s = IOIteratorNext(it)) != IO_OBJECT_NULL) {
      if (n < max)
         out[n++] = s;
      else
         IOObjectRelease(s);
   }
   IOObjectRelease(it);

   if (pgpu_trace_enabled())
      fprintf(stderr, "pgpu: %u %s service(s)\n", n, cls);
   return n;
}

void
pgpu_service_release(pgpu_service_t service)
{
   if (service != IO_OBJECT_NULL)
      IOObjectRelease(service);
}

void
pgpu_service_retain(pgpu_service_t service)
{
   if (service != IO_OBJECT_NULL)
      IOObjectRetain(service);
}

int
pgpu_open(pgpu_service_t service, pgpu_conn_t *conn_out)
{
   io_connect_t conn = IO_OBJECT_NULL;
   kern_return_t kr = IOServiceOpen(service, mach_task_self(), PGPU_UC_TYPE, &conn);
   if (pgpu_trace_enabled())
      fprintf(stderr, "pgpu: IOServiceOpen(type 0x%08x) kr 0x%x conn 0x%x\n",
              PGPU_UC_TYPE, kr, conn);
   if (kr == KERN_SUCCESS)
      *conn_out = conn;
   return kr;
}

void
pgpu_close(pgpu_conn_t conn)
{
   if (conn != IO_OBJECT_NULL) {
      IOServiceClose(conn);
      if (pgpu_trace_enabled())
         fprintf(stderr, "pgpu: IOServiceClose(0x%x)\n", conn);
   }
}

int
pgpu_call(pgpu_conn_t conn, uint32_t selector,
          const void *in, size_t in_size,
          void *out, size_t out_size)
{
   size_t out_cnt = out_size;
   kern_return_t kr = IOConnectCallStructMethod(conn, selector,
                                                in_size ? in : NULL, in_size,
                                                out_size ? out : NULL, &out_cnt);
   if (kr == KERN_SUCCESS && out_cnt < out_size)
      kr = kIOReturnUnderrun;

   if (pgpu_trace_enabled() && selector != PGPU_SEL_WAIT)
      fprintf(stderr, "pgpu: %s in %zu out %zu/%zu kr 0x%x\n",
              pgpu_sel_name(selector), in_size, out_cnt, out_size, kr);
   return kr;
}

int
pgpu_map(pgpu_conn_t conn, uint32_t handle, void **addr_out, uint64_t *size_out)
{
   mach_vm_address_t addr = 0;
   mach_vm_size_t size = 0;
   kern_return_t kr = IOConnectMapMemory64(conn, handle, mach_task_self(),
                                           &addr, &size,
                                           kIOMapAnywhere | kIOMapDefaultCache);
   if (pgpu_trace_enabled())
      fprintf(stderr, "pgpu: map handle %u -> 0x%llx size 0x%llx kr 0x%x\n",
              handle, (unsigned long long)addr, (unsigned long long)size, kr);
   if (kr == KERN_SUCCESS) {
      *addr_out = (void *)(uintptr_t)addr;
      *size_out = size;
   }
   return kr;
}

int
pgpu_unmap(pgpu_conn_t conn, uint32_t handle, void *addr)
{
   kern_return_t kr = IOConnectUnmapMemory64(conn, handle, mach_task_self(),
                                             (mach_vm_address_t)(uintptr_t)addr);
   if (pgpu_trace_enabled())
      fprintf(stderr, "pgpu: unmap handle %u 0x%llx kr 0x%x\n", handle,
              (unsigned long long)(uintptr_t)addr, kr);
   return kr;
}
