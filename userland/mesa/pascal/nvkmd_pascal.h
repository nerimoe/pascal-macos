/*
 * nvkmd/pascal: NVK kernel-mode-driver backend for the PascalGPU IOKit kext
 * (GP10x on macOS).  Shape follows nvkmd/nouveau; the kernel contract is
 * pascal_gpu_uapi.h (a verbatim copy of pascal-macos/include/).
 *
 * SPDX-License-Identifier: MIT
 */
#ifndef NVKMD_PASCAL_H
#define NVKMD_PASCAL_H 1

#include "nvkmd/nvkmd.h"
#include "util/list.h"
#include "util/simple_mtx.h"
#include "util/vma.h"
#include "vk_sync.h"

#include "pascal_gpu_uapi.h"
#include "pgpu_iokit.h"

#include <stdbool.h>
#include <stdint.h>

/* NullMoth's private "keep sysmem GPU-cacheable" hint (nvk_device_memory.c) */
#define NVKMD_PASCAL_MEM_GPU_CACHED ((enum nvkmd_mem_flags)(1u << 6))

/*
 * Physical device
 */
struct nvkmd_pascal_pdev {
   struct nvkmd_pdev base;

   pgpu_service_t service;
   struct pgpu_info info;

   struct vk_sync_type sync_type;
   const struct vk_sync_type *sync_types[2];
};

NVKMD_DECL_SUBCLASS(pdev, pascal);

/* Visits every PascalGPU service.  *found_out counts the services for which a
 * pdev was created (even if the visitor then declined it), so the caller can
 * decide whether to fall back to another backend.
 */
VkResult nvkmd_pascal_enum_pdev(struct vk_object_base *log_obj,
                                enum nvk_debug debug_flags,
                                nvkmd_enum_pdev_visitor visitor,
                                void *arg, uint32_t *found_out);

/*
 * Channel record.  Owned by the dev and only freed with it, so sync points
 * may keep pointing at it after the ctx that created it is gone.
 */
struct nvkmd_pascal_chan {
   struct list_head link;
   struct nvkmd_pascal_dev *dev;
   uint32_t id;
   uint64_t completed;  /* atomic: last completed seq seen from the kernel */
   uint64_t submitted;  /* atomic: last seq returned by EXEC */
   bool retired;        /* ctx destroyed after a full sync: everything done */
   bool error;          /* kernel reported a channel error */
};

/*
 * Device (one IOKit connection == one GPU address space)
 */
struct nvkmd_pascal_dev {
   struct nvkmd_dev base;

   pgpu_conn_t conn;

   simple_mtx_t heap_mutex;
   struct util_vma_heap heap;
   struct util_vma_heap replay_heap;
   uint64_t heap_start, heap_end;
   uint64_t replay_start, replay_end;

   simple_mtx_t chans_mutex;
   struct list_head chans;

   /* EXEC + sequence publication must not race drained unmaps. Lock before chans_mutex. */
   simple_mtx_t submit_mutex;

   /* Zeroed SYSMEM bound behind every ordinary VA range (0 = none), see
    * nvkmd_pascal_alloc_va.
    */
   uint32_t guard_handle;
   uint32_t live_vas;
};

/* Metal kernels read a little past the end of their buffers (vector loads,
 * unrolled tails).  Apple's and NVIDIA's drivers round allocations up to big
 * pages so such reads land in mapped memory; with 4 KiB PTEs they fault the
 * whole channel.
 */
#define PASCAL_VA_GUARD_B (64ull << 10)

NVKMD_DECL_SUBCLASS(dev, pascal);

VkResult nvkmd_pascal_create_dev(struct nvkmd_pdev *pdev,
                                 struct vk_object_base *log_obj,
                                 struct nvkmd_dev **dev_out);

VkResult nvkmd_pascal_kr_to_vk(int kr, VkResult dflt);

static inline int
nvkmd_pascal_call(struct nvkmd_pascal_dev *dev, uint32_t sel,
                  const void *in, size_t in_size, void *out, size_t out_size)
{
   return pgpu_call(dev->conn, sel, in, in_size, out, out_size);
}

/* Channel helpers (nvkmd_pascal_ctx.c) */
struct nvkmd_pascal_chan *
nvkmd_pascal_chan_create(struct nvkmd_pascal_dev *dev, uint32_t id);

/* Returns true if seq has completed on chan.  If poll, asks the kernel
 * (PGPU_SEL_WAIT with timeout 0) when the cached value is not enough.
 */
bool nvkmd_pascal_chan_done(struct nvkmd_pascal_chan *chan, uint64_t seq,
                            bool poll);

/* Blocks up to timeout_ms; VK_SUCCESS, VK_TIMEOUT or VK_ERROR_DEVICE_LOST */
VkResult nvkmd_pascal_chan_wait(struct nvkmd_pascal_chan *chan, uint64_t seq,
                                uint32_t timeout_ms);

/* Waits forever (in bounded kernel waits); SUCCESS or DEVICE_LOST */
VkResult nvkmd_pascal_chan_wait_forever(struct nvkmd_pascal_chan *chan,
                                        uint64_t seq,
                                        struct vk_object_base *log_obj);

/*
 * Memory
 */
struct nvkmd_pascal_mem {
   struct nvkmd_mem base;

   uint32_t handle;
   bool sysmem;

   /* A single IOKit mapping, shared by internal and client maps */
   simple_mtx_t iomap_mutex;
   void *iomap;
   uint32_t iomap_refs;
   void *host_ptr; /* imported pages of this process, see nvkmd_pascal_import_host_mem */
};

NVKMD_DECL_SUBCLASS(mem, pascal);

VkResult nvkmd_pascal_alloc_mem(struct nvkmd_dev *dev,
                                struct vk_object_base *log_obj,
                                uint64_t size_B, uint64_t align_B,
                                enum nvkmd_mem_flags flags,
                                struct nvkmd_mem **mem_out);

VkResult nvkmd_pascal_alloc_tiled_mem(struct nvkmd_dev *dev,
                                      struct vk_object_base *log_obj,
                                      uint64_t size_B, uint64_t align_B,
                                      uint8_t pte_kind, uint16_t tile_mode,
                                      enum nvkmd_mem_flags flags,
                                      struct nvkmd_mem **mem_out);

VkResult nvkmd_pascal_import_host_mem(struct nvkmd_dev *dev,
                                      struct vk_object_base *log_obj,
                                      void *host_ptr, uint64_t size_B,
                                      enum nvkmd_mem_flags flags,
                                      struct nvkmd_mem **mem_out);

VkResult nvkmd_pascal_import_dma_buf(struct nvkmd_dev *dev,
                                     struct vk_object_base *log_obj,
                                     int fd, struct nvkmd_mem **mem_out);

/*
 * Virtual address ranges
 */
struct nvkmd_pascal_va {
   struct nvkmd_va base;
   uint64_t guard_B;  /* reserved and bound to the device guard after base.size_B */
};

NVKMD_DECL_SUBCLASS(va, pascal);

VkResult nvkmd_pascal_alloc_va(struct nvkmd_dev *dev,
                               struct vk_object_base *log_obj,
                               enum nvkmd_va_flags flags, uint8_t pte_kind,
                               uint64_t size_B, uint64_t align_B,
                               uint64_t fixed_addr, struct nvkmd_va **va_out);

VkResult nvkmd_pascal_vm_bind(struct nvkmd_pascal_dev *dev,
                              struct vk_object_base *log_obj,
                              uint32_t handle, uint8_t pte_kind,
                              uint64_t mem_offset_B, uint64_t va,
                              uint64_t size_B);

VkResult nvkmd_pascal_vm_unbind(struct nvkmd_pascal_dev *dev,
                                struct vk_object_base *log_obj,
                                uint64_t va, uint64_t size_B);

/*
 * Contexts
 */
struct nvkmd_pascal_exec_ctx {
   struct nvkmd_ctx base;
   bool async;  /* opens its channel on first use */

   struct nvkmd_pascal_chan *chan;

   /* SET_OBJECT push for the GR subchannels, kept until the ctx dies */
   struct nvkmd_mem *init_push;

   /* Batched GPFIFO entries for the next PGPU_SEL_EXEC */
   struct pgpu_exec_in req;
};

NVKMD_DECL_SUBCLASS(ctx, pascal_exec);

struct nvkmd_pascal_bind_ctx {
   struct nvkmd_ctx base;
};

NVKMD_DECL_SUBCLASS(ctx, pascal_bind);

VkResult nvkmd_pascal_create_ctx(struct nvkmd_dev *dev,
                                 struct vk_object_base *log_obj,
                                 enum nvkmd_engines engines,
                                 struct nvkmd_ctx **ctx_out);

/*
 * Sync type: binary + timeline, backed by (channel, seq) points
 */
struct nvkmd_pascal_sync_point {
   struct nvkmd_pascal_chan *chan;
   uint64_t seq;
   uint64_t value;
};

struct nvkmd_pascal_sync {
   struct vk_sync base;

   /* Value known to be reached (CPU signals and completed GPU points) */
   uint64_t value;
   /* Highest value with a signal operation submitted or done */
   uint64_t pending;

   uint32_t point_count, point_cap;
   struct nvkmd_pascal_sync_point *points;
};

void nvkmd_pascal_sync_finish(struct vk_device *device, struct vk_sync *sync);

static inline struct nvkmd_pascal_sync *
vk_sync_as_nvkmd_pascal_sync(struct vk_sync *sync)
{
   if (sync->type->finish != nvkmd_pascal_sync_finish)
      return NULL;
   return container_of(sync, struct nvkmd_pascal_sync, base);
}

struct vk_sync_type nvkmd_pascal_sync_get_type(void);

/* Records that `value` will be reached when (chan, seq) completes */
void nvkmd_pascal_sync_add_point(struct vk_sync *sync, uint64_t value,
                                 struct nvkmd_pascal_chan *chan, uint64_t seq);

/* CPU signal (used by the synchronous bind ctx) */
void nvkmd_pascal_sync_cpu_signal(struct vk_sync *sync, uint64_t value);

/* Makes the work that follows on `chan` wait for every wait in `waits`:
 * points on `chan` itself are ordered by the channel, everything else is
 * waited for on the CPU.  chan may be NULL (bind ctx: wait for all).
 */
VkResult nvkmd_pascal_sync_wait_for_gpu(struct nvkmd_pascal_chan *chan,
                                        struct vk_object_base *log_obj,
                                        uint32_t wait_count,
                                        const struct vk_sync_wait *waits);

#endif /* NVKMD_PASCAL_H */
