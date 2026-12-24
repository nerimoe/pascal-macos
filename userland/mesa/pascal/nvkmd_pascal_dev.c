/*
 * nvkmd/pascal device: one IOKit connection (= one GPU address space) per
 * VkDevice, user-space VA heaps inside [info.va_start, info.va_end).
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "util/u_math.h"
#include "util/u_memory.h"
#include "vk_log.h"

#include <inttypes.h>
#include <stdio.h>

/* util_vma_heap uses 0 as its failure value, so never hand out page 0 */
#define PASCAL_VA_MIN_START (1ull << 16)

VkResult
nvkmd_pascal_create_dev(struct nvkmd_pdev *_pdev,
                        struct vk_object_base *log_obj,
                        struct nvkmd_dev **dev_out)
{
   struct nvkmd_pascal_pdev *pdev = nvkmd_pascal_pdev(_pdev);
   const struct pgpu_info *info = &pdev->info;

   struct nvkmd_pascal_dev *dev = CALLOC_STRUCT(nvkmd_pascal_dev);
   if (dev == NULL)
      return vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);

   int kr = pgpu_open(pdev->service, &dev->conn);
   if (kr != 0) {
      FREE(dev);
      return vk_errorf(log_obj, VK_ERROR_INITIALIZATION_FAILED,
                       "PascalGPU: IOServiceOpen failed (0x%x)", kr);
   }

   dev->base.ops = &nvkmd_pascal_dev_ops;
   dev->base.pdev = &pdev->base;
   dev->base.va_start = info->va_start;
   dev->base.va_end = info->va_end;

   list_inithead(&dev->base.mems);
   simple_mtx_init(&dev->base.mems_mutex, mtx_plain);

   list_inithead(&dev->chans);
   simple_mtx_init(&dev->chans_mutex, mtx_plain);
   simple_mtx_init(&dev->submit_mutex, mtx_plain);

   /* Main heap: the lower 3/4 of the range; capture/replay heap: the rest
    * (nouveau uses [4K, 2^38) + [2^38, kernel reservation)).
    */
   const uint64_t start = align64(MAX2(info->va_start, PASCAL_VA_MIN_START),
                                  1ull << 16);
   const uint64_t end = info->va_end & ~((1ull << 16) - 1);
   assert(end > start);
   uint64_t split = start + ((end - start) / 4) * 3;
   split &= ~((1ull << 21) - 1);
   if (split <= start)
      split = end;

   dev->heap_start = start;
   dev->heap_end = split;
   dev->replay_start = split;
   dev->replay_end = end;

   simple_mtx_init(&dev->heap_mutex, mtx_plain);
   util_vma_heap_init(&dev->heap, dev->heap_start,
                      dev->heap_end - dev->heap_start);
   util_vma_heap_init(&dev->replay_heap, dev->replay_start,
                      dev->replay_end - dev->replay_start);

   struct pgpu_mem_new_in gin = {
      .size = PASCAL_VA_GUARD_B,
      .align = PASCAL_VA_GUARD_B,
      .flags = PGPU_MEM_SYSMEM,
   };
   struct pgpu_mem_new_out gout = { 0 };
   if (nvkmd_pascal_call(dev, PGPU_SEL_MEM_NEW, &gin, sizeof(gin),
                         &gout, sizeof(gout)) == 0)
      dev->guard_handle = gout.handle;

   if (pgpu_trace_enabled())
      fprintf(stderr, "nvk/pascal: dev conn 0x%x heap [0x%" PRIx64 ", 0x%"
              PRIx64 ") replay [0x%" PRIx64 ", 0x%" PRIx64 ")\n", dev->conn,
              dev->heap_start, dev->heap_end, dev->replay_start,
              dev->replay_end);

   *dev_out = &dev->base;
   return VK_SUCCESS;
}

static void
nvkmd_pascal_dev_destroy(struct nvkmd_dev *_dev)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);

   /* All contexts are destroyed by now; drop the channel records */
   list_for_each_entry_safe(struct nvkmd_pascal_chan, chan, &dev->chans, link) {
      list_del(&chan->link);
      FREE(chan);
   }

   util_vma_heap_finish(&dev->heap);
   util_vma_heap_finish(&dev->replay_heap);
   simple_mtx_destroy(&dev->heap_mutex);
   simple_mtx_destroy(&dev->chans_mutex);
   simple_mtx_destroy(&dev->submit_mutex);

   /* Closing the connection tears down the address space and any objects
    * the kernel still holds for us.
    */
   pgpu_close(dev->conn);
   FREE(dev);
}

static VkResult
nvkmd_pascal_dev_get_gpu_timestamp_checked(struct nvkmd_dev *_dev,
                                           uint64_t *timestamp)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);
   struct pgpu_time_out out = { 0 };

   int kr = nvkmd_pascal_call(dev, PGPU_SEL_TIME, NULL, 0, &out, sizeof(out));
   if (kr != 0)
      return nvkmd_pascal_kr_to_vk(kr, VK_ERROR_UNKNOWN);

   *timestamp = out.ns;
   return VK_SUCCESS;
}

static uint64_t
nvkmd_pascal_dev_get_gpu_timestamp(struct nvkmd_dev *dev)
{
   uint64_t ts = 0;
   if (nvkmd_pascal_dev_get_gpu_timestamp_checked(dev, &ts) != VK_SUCCESS)
      return 0;
   return ts;
}

const struct nvkmd_dev_ops nvkmd_pascal_dev_ops = {
   .destroy = nvkmd_pascal_dev_destroy,
   .get_gpu_timestamp = nvkmd_pascal_dev_get_gpu_timestamp,
   .get_gpu_timestamp_checked = nvkmd_pascal_dev_get_gpu_timestamp_checked,
   .get_drm_fd = NULL,
   .alloc_mem = nvkmd_pascal_alloc_mem,
   .alloc_tiled_mem = nvkmd_pascal_alloc_tiled_mem,
   .import_dma_buf = nvkmd_pascal_import_dma_buf,
   .import_host_mem = nvkmd_pascal_import_host_mem,
   .alloc_va = nvkmd_pascal_alloc_va,
   .create_ctx = nvkmd_pascal_create_ctx,
};
