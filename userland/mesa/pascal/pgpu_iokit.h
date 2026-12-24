/*
 * Thin IOKit transport for the PascalGPU kext (nvkmd/pascal).
 *
 * Kept free of Mesa headers so that <IOKit/IOKitLib.h> never meets Mesa's
 * macros, and free of IOKit types so that Mesa code never needs IOKit headers.
 * All functions return a kern_return_t (0 == KERN_SUCCESS).
 *
 * SPDX-License-Identifier: MIT
 */
#ifndef PGPU_IOKIT_H
#define PGPU_IOKIT_H 1

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* io_service_t / io_connect_t are mach_port_t (unsigned int) */
typedef uint32_t pgpu_service_t;
typedef uint32_t pgpu_conn_t;

#define PGPU_MAX_SERVICES 8

/* Fills up to max retained PascalGPU services; returns how many. */
unsigned pgpu_enum_services(pgpu_service_t *out, unsigned max);
void pgpu_service_release(pgpu_service_t service);
void pgpu_service_retain(pgpu_service_t service);

int pgpu_open(pgpu_service_t service, pgpu_conn_t *conn_out);
void pgpu_close(pgpu_conn_t conn);

/* IOConnectCallStructMethod; fails if the kernel returns a short output. */
int pgpu_call(pgpu_conn_t conn, uint32_t selector,
              const void *in, size_t in_size,
              void *out, size_t out_size);

/* IOConnectMapMemory64(conn, handle, mach_task_self(), ..., kIOMapAnywhere) */
int pgpu_map(pgpu_conn_t conn, uint32_t handle, void **addr_out, uint64_t *size_out);
int pgpu_unmap(pgpu_conn_t conn, uint32_t handle, void *addr);

enum pgpu_kr_class {
   PGPU_KR_OK = 0,
   PGPU_KR_NO_MEMORY,
   PGPU_KR_DEVICE_LOST,
   PGPU_KR_OTHER,
};
enum pgpu_kr_class pgpu_kr_class(int kr);

/* "PGPU_TRACE=1" logs every call to stderr */
int pgpu_trace_enabled(void);
const char *pgpu_sel_name(uint32_t selector);

#ifdef __cplusplus
}
#endif

#endif /* PGPU_IOKIT_H */
