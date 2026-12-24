/*
 * nvkmd/pascal memory objects.
 *
 * VRAM is device-local and never CPU-mappable through this uAPI; everything
 * the CPU may map (CAN_MAP) or that asks for GART lives in coherent SYSMEM.
 * Like nouveau, every BO gets a GPU VA and is bound at allocation time.
 *
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "util/bitscan.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "vk_log.h"

#include <inttypes.h>
#include <stdio.h>

static VkResult
create_mem_or_free_handle(struct nvkmd_pascal_dev *dev,
                          struct vk_object_base *log_obj,
                          enum nvkmd_mem_flags flags,
                          uint32_t handle, bool sysmem, uint64_t size_B,
                          uint8_t pte_kind, uint64_t va_align_B,
                          struct nvkmd_mem **mem_out)
{
   VkResult result;

   struct nvkmd_pascal_mem *mem = CALLOC_STRUCT(nvkmd_pascal_mem);
   if (mem == NULL) {
      result = vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);
      goto fail_handle;
   }

   va_align_B = MAX2(dev->base.pdev->bind_align_B, va_align_B);
   nvkmd_mem_init(&dev->base, &mem->base, &nvkmd_pascal_mem_ops,
                  flags, size_B, va_align_B);
   mem->handle = handle;
   mem->sysmem = sysmem;
   simple_mtx_init(&mem->iomap_mutex, mtx_plain);

   result = nvkmd_dev_alloc_va(&dev->base, log_obj,
                               sysmem ? NVKMD_VA_GART : 0, pte_kind,
                               size_B, va_align_B, 0 /* fixed_addr */,
                               &mem->base.va);
   if (result != VK_SUCCESS)
      goto fail_mem;

   result = nvkmd_va_bind_mem(mem->base.va, log_obj, 0 /* va_offset_B */,
                              &mem->base, 0 /* mem_offset_B */, size_B);
   if (result != VK_SUCCESS)
      goto fail_va;

   *mem_out = &mem->base;
   return VK_SUCCESS;

fail_va:
   nvkmd_va_free(mem->base.va);
fail_mem:
   simple_mtx_destroy(&mem->iomap_mutex);
   FREE(mem);
fail_handle: {
      struct pgpu_handle h = { .handle = handle };
      nvkmd_pascal_call(dev, PGPU_SEL_MEM_FREE, &h, sizeof(h), NULL, 0);
   }
   return result;
}

static bool
place_in_sysmem(const struct nvkmd_pdev *pdev, enum nvkmd_mem_flags flags)
{
   if (pdev->debug_flags & NVK_DEBUG_FORCE_GART)
      return true;

   /* No CPU access to VRAM in this uAPI (no BAR1 user mappings) */
   if (flags & (NVKMD_MEM_CAN_MAP | NVKMD_MEM_GART | NVKMD_MEM_BAR))
      return true;

   if (pdev->dev_info.vram_size_B == 0)
      return true;

   return false;
}

VkResult
nvkmd_pascal_alloc_tiled_mem(struct nvkmd_dev *_dev,
                             struct vk_object_base *log_obj,
                             uint64_t size_B, uint64_t align_B,
                             uint8_t pte_kind, uint16_t tile_mode,
                             enum nvkmd_mem_flags flags,
                             struct nvkmd_mem **mem_out)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);
   const struct nvkmd_pdev *pdev = dev->base.pdev;

   assert(util_bitcount(flags & NVKMD_MEM_PLACEMENT_FLAGS) == 1);

   const bool sysmem = place_in_sysmem(pdev, flags);

   if ((flags & NVKMD_MEM_VRAM) && sysmem && (flags & NVKMD_MEM_CAN_MAP) &&
       unlikely(pgpu_trace_enabled()))
      fprintf(stderr, "nvk/pascal: mappable VRAM request placed in SYSMEM\n");

   /* NullMoth-private hints that mean nothing here */
   flags &= ~(NVKMD_PASCAL_MEM_GPU_CACHED | NVKMD_MEM_BAR);

   /* All maps are coherent: SYSMEM is snooped, VRAM is never mapped */
   flags |= NVKMD_MEM_COHERENT;

   assert(util_is_power_of_two_or_zero64(align_B));
   align_B = MAX2(align_B, pdev->bind_align_B);
   size_B = align64(size_B, align_B);

   struct pgpu_mem_new_in in = {
      .size = size_B,
      .align = align_B,
      .flags = sysmem ? PGPU_MEM_SYSMEM : PGPU_MEM_VRAM,
   };
   struct pgpu_mem_new_out out = { 0 };
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_MEM_NEW, &in, sizeof(in),
                              &out, sizeof(out));
   if (kr != 0) {
      return vk_errorf(log_obj, nvkmd_pascal_kr_to_vk(kr, VK_ERROR_OUT_OF_DEVICE_MEMORY),
                       "PGPU_SEL_MEM_NEW(%s, 0x%" PRIx64 " B, align 0x%" PRIx64
                       ") failed: 0x%x", sysmem ? "SYSMEM" : "VRAM",
                       size_B, align_B, kr);
   }

   /* The kernel may round up; we only ever bind what we asked for */
   assert(out.size >= size_B);

   return create_mem_or_free_handle(dev, log_obj, flags, out.handle, sysmem,
                                    size_B, pte_kind, align_B, mem_out);
}

VkResult
nvkmd_pascal_alloc_mem(struct nvkmd_dev *dev,
                       struct vk_object_base *log_obj,
                       uint64_t size_B, uint64_t align_B,
                       enum nvkmd_mem_flags flags,
                       struct nvkmd_mem **mem_out)
{
   return nvkmd_pascal_alloc_tiled_mem(dev, log_obj, size_B, align_B,
                                       0 /* pte_kind */, 0 /* tile_mode */,
                                       flags, mem_out);
}

VkResult
nvkmd_pascal_import_host_mem(struct nvkmd_dev *_dev,
                             struct vk_object_base *log_obj,
                             void *host_ptr, uint64_t size_B,
                             enum nvkmd_mem_flags flags,
                             struct nvkmd_mem **mem_out)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);
   struct pgpu_mem_import_in in = {
      .addr = (uintptr_t)host_ptr,
      .size = size_B,
   };
   struct pgpu_mem_new_out out = { 0 };
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_MEM_IMPORT, &in, sizeof(in),
                              &out, sizeof(out));
   if (kr != 0) {
      return vk_errorf(log_obj, VK_ERROR_INVALID_EXTERNAL_HANDLE,
                       "PGPU_SEL_MEM_IMPORT(%p, 0x%" PRIx64 " B) failed: 0x%x",
                       host_ptr, size_B, kr);
   }

   flags &= ~(NVKMD_MEM_PLACEMENT_FLAGS | NVKMD_PASCAL_MEM_GPU_CACHED);
   flags |= NVKMD_MEM_GART | NVKMD_MEM_CAN_MAP | NVKMD_MEM_COHERENT;
   VkResult result =
      create_mem_or_free_handle(dev, log_obj, flags, out.handle, true, size_B,
                                0 /* pte_kind */, _dev->pdev->bind_align_B,
                                mem_out);
   if (result == VK_SUCCESS)
      nvkmd_pascal_mem(*mem_out)->host_ptr = host_ptr;
   return result;
}

VkResult
nvkmd_pascal_import_dma_buf(struct nvkmd_dev *dev,
                            struct vk_object_base *log_obj,
                            int fd, struct nvkmd_mem **mem_out)
{
   /* has_dma_buf == false; also reached by NullMoth's IOSurface staging */
   return vk_errorf(log_obj, VK_ERROR_INVALID_EXTERNAL_HANDLE,
                    "nvk/pascal: external memory import is not supported");
}

static void
nvkmd_pascal_mem_free(struct nvkmd_mem *_mem)
{
   struct nvkmd_pascal_mem *mem = nvkmd_pascal_mem(_mem);
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_mem->dev);

   /* Core unmaps map/client_map first; both share one IOKit mapping */
   if (mem->iomap != NULL) {
      pgpu_unmap(dev->conn, mem->handle, mem->iomap);
      mem->iomap = NULL;
   }

   nvkmd_va_free(mem->base.va);

   struct pgpu_handle h = { .handle = mem->handle };
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_MEM_FREE, &h, sizeof(h), NULL, 0);
   if (kr != 0)
      fprintf(stderr, "nvk/pascal: PGPU_SEL_MEM_FREE(%u) failed: 0x%x\n",
              mem->handle, kr);

   simple_mtx_destroy(&mem->iomap_mutex);
   FREE(mem);
}

static VkResult
nvkmd_pascal_mem_map(struct nvkmd_mem *_mem,
                     struct vk_object_base *log_obj,
                     enum nvkmd_mem_map_flags map_flags,
                     void *fixed_addr,
                     void **map_out)
{
   struct nvkmd_pascal_mem *mem = nvkmd_pascal_mem(_mem);
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_mem->dev);
   VkResult result = VK_SUCCESS;

   if (!mem->sysmem) {
      return vk_errorf(log_obj, VK_ERROR_MEMORY_MAP_FAILED,
                       "nvk/pascal: VRAM is not CPU-mappable");
   }

   if (map_flags & NVKMD_MEM_MAP_FIXED) {
      /* has_map_fixed == false */
      return vk_errorf(log_obj, VK_ERROR_MEMORY_MAP_FAILED,
                       "nvk/pascal: fixed-address maps are not supported");
   }

   if (mem->host_ptr != NULL) {
      *map_out = mem->host_ptr;
      return VK_SUCCESS;
   }

   simple_mtx_lock(&mem->iomap_mutex);
   if (mem->iomap == NULL) {
      void *addr = NULL;
      uint64_t size = 0;
      int kr = pgpu_map(dev->conn, mem->handle, &addr, &size);
      if (kr != 0 || size < mem->base.size_B) {
         if (kr == 0)
            pgpu_unmap(dev->conn, mem->handle, addr);
         result = vk_errorf(log_obj, VK_ERROR_MEMORY_MAP_FAILED,
                            "IOConnectMapMemory64(handle %u) failed: 0x%x "
                            "(size 0x%" PRIx64 ")", mem->handle, kr, size);
      } else {
         mem->iomap = addr;
      }
   }
   if (result == VK_SUCCESS) {
      mem->iomap_refs++;
      *map_out = mem->iomap;
   }
   simple_mtx_unlock(&mem->iomap_mutex);

   return result;
}

static void
nvkmd_pascal_mem_unmap(struct nvkmd_mem *_mem,
                       enum nvkmd_mem_map_flags flags,
                       void *map)
{
   struct nvkmd_pascal_mem *mem = nvkmd_pascal_mem(_mem);
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_mem->dev);

   if (mem->host_ptr != NULL)
      return;

   simple_mtx_lock(&mem->iomap_mutex);
   assert(map == mem->iomap && mem->iomap_refs > 0);
   if (--mem->iomap_refs == 0) {
      pgpu_unmap(dev->conn, mem->handle, mem->iomap);
      mem->iomap = NULL;
   }
   simple_mtx_unlock(&mem->iomap_mutex);
}

static VkResult
nvkmd_pascal_mem_overmap(struct nvkmd_mem *mem,
                         struct vk_object_base *log_obj,
                         enum nvkmd_mem_map_flags flags,
                         void *map)
{
   /* has_overmap == false */
   return vk_errorf(log_obj, VK_ERROR_MEMORY_MAP_FAILED,
                    "nvk/pascal: overmap is not supported");
}

static void
nvkmd_pascal_mem_sync_noop(struct nvkmd_mem *mem,
                           uint64_t offset_B, uint64_t range_B)
{
   /* Every mapping is coherent */
}

static VkResult
nvkmd_pascal_mem_export_dma_buf(struct nvkmd_mem *mem,
                                struct vk_object_base *log_obj,
                                int *fd_out)
{
   return vk_errorf(log_obj, VK_ERROR_FEATURE_NOT_PRESENT,
                    "nvk/pascal: memory export is not supported");
}

static uint32_t
nvkmd_pascal_mem_log_handle(struct nvkmd_mem *mem)
{
   return nvkmd_pascal_mem(mem)->handle;
}

const struct nvkmd_mem_ops nvkmd_pascal_mem_ops = {
   .free = nvkmd_pascal_mem_free,
   .map = nvkmd_pascal_mem_map,
   .unmap = nvkmd_pascal_mem_unmap,
   .overmap = nvkmd_pascal_mem_overmap,
   .sync_to_gpu = nvkmd_pascal_mem_sync_noop,
   .sync_from_gpu = nvkmd_pascal_mem_sync_noop,
   .export_dma_buf = nvkmd_pascal_mem_export_dma_buf,
   .log_handle = nvkmd_pascal_mem_log_handle,
};
