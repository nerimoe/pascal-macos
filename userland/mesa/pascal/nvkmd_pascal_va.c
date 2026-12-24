/*
 * nvkmd/pascal GPU virtual address ranges.  Addresses come from user-space
 * util_vma_heaps inside the kext's [va_start, va_end); binds are synchronous
 * PGPU_SEL_VM_BIND / PGPU_SEL_VM_UNBIND calls.
 *
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "util/u_atomic.h"
#include "util/u_math.h"
#include "util/u_memory.h"
#include "vk_log.h"

#include <inttypes.h>
#include <stdio.h>

static VkResult nvkmd_pascal_dev_drain(struct nvkmd_pascal_dev *dev);

VkResult
nvkmd_pascal_vm_bind(struct nvkmd_pascal_dev *dev,
                     struct vk_object_base *log_obj,
                     uint32_t handle, uint8_t pte_kind,
                     uint64_t mem_offset_B, uint64_t va, uint64_t size_B)
{
   struct pgpu_vm_bind req = {
      .handle = handle,
      .pte_kind = pte_kind,
      .mem_offset = mem_offset_B,
      .va = va,
      .size = size_B,
   };
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_VM_BIND, &req, sizeof(req), NULL, 0);
   if (kr != 0) {
      return vk_errorf(log_obj, nvkmd_pascal_kr_to_vk(kr, VK_ERROR_UNKNOWN),
                       "PGPU_SEL_VM_BIND(mem %u +0x%" PRIx64 " -> [0x%" PRIx64
                       ", 0x%" PRIx64 ") kind 0x%x) failed: 0x%x", handle,
                       mem_offset_B, va, va + size_B, pte_kind, kr);
   }
   return VK_SUCCESS;
}

VkResult
nvkmd_pascal_vm_unbind(struct nvkmd_pascal_dev *dev,
                       struct vk_object_base *log_obj,
                       uint64_t va, uint64_t size_B)
{
   struct pgpu_vm_unbind req = {
      .va = va,
      .size = size_B,
   };
   simple_mtx_lock(&dev->submit_mutex);
   VkResult drained = nvkmd_pascal_dev_drain(dev);
   int kr = drained == VK_SUCCESS ?
      nvkmd_pascal_call(dev, PGPU_SEL_VM_UNBIND, &req, sizeof(req), NULL, 0) : 0;
   simple_mtx_unlock(&dev->submit_mutex);
   if (drained != VK_SUCCESS)
      return vk_errorf(log_obj, drained, "PascalGPU channel drain before unbind failed");
   if (kr != 0) {
      return vk_errorf(log_obj, nvkmd_pascal_kr_to_vk(kr, VK_ERROR_UNKNOWN),
                       "PGPU_SEL_VM_UNBIND([0x%" PRIx64 ", 0x%" PRIx64
                       ")) failed: 0x%x", va, va + size_B, kr);
   }
   return VK_SUCCESS;
}

static VkResult MUST_CHECK
alloc_heap_addr_locked(struct nvkmd_pascal_dev *dev,
                       struct vk_object_base *log_obj,
                       enum nvkmd_va_flags flags,
                       uint64_t size_B, uint64_t align_B,
                       uint64_t fixed_addr, uint64_t *addr_out)
{
   if (flags & NVKMD_VA_ALLOC_FIXED) {
      assert(flags & NVKMD_VA_REPLAY);
      if (fixed_addr < dev->replay_start ||
          fixed_addr + size_B > dev->replay_end) {
         return vk_errorf(log_obj, VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS,
                          "Capture address 0x%" PRIx64 " not in the replay "
                          "heap address range [0x%" PRIx64 ", 0x%" PRIx64 ")",
                          fixed_addr, dev->replay_start, dev->replay_end);
      }

      if (fixed_addr & (align_B - 1)) {
         return vk_errorf(log_obj, VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS,
                          "Unaligned capture address: 0x%" PRIx64, fixed_addr);
      }

      if (!util_vma_heap_alloc_addr(&dev->replay_heap, fixed_addr, size_B)) {
         return vk_errorf(log_obj, VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS,
                          "Replay address collision: 0x%" PRIx64, fixed_addr);
      }

      *addr_out = fixed_addr;
   } else {
      struct util_vma_heap *heap =
         (flags & NVKMD_VA_REPLAY) ? &dev->replay_heap : &dev->heap;
      *addr_out = util_vma_heap_alloc(heap, size_B, align_B);
      if (*addr_out == 0) {
         return vk_errorf(log_obj, VK_ERROR_OUT_OF_DEVICE_MEMORY,
                          "Failed to allocate virtual address range");
      }
   }

   return VK_SUCCESS;
}

static void
free_heap_addr(struct nvkmd_pascal_dev *dev, enum nvkmd_va_flags flags,
               uint64_t addr, uint64_t size_B)
{
   simple_mtx_lock(&dev->heap_mutex);
   if (flags & NVKMD_VA_REPLAY) {
      assert(addr >= dev->replay_start && addr + size_B <= dev->replay_end);
      util_vma_heap_free(&dev->replay_heap, addr, size_B);
   } else {
      assert(addr >= dev->heap_start && addr + size_B <= dev->heap_end);
      util_vma_heap_free(&dev->heap, addr, size_B);
   }
   simple_mtx_unlock(&dev->heap_mutex);
}

VkResult
nvkmd_pascal_alloc_va(struct nvkmd_dev *_dev,
                      struct vk_object_base *log_obj,
                      enum nvkmd_va_flags flags, uint8_t pte_kind,
                      uint64_t size_B, uint64_t align_B,
                      uint64_t fixed_addr, struct nvkmd_va **va_out)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);
   VkResult result;

   struct nvkmd_pascal_va *va = CALLOC_STRUCT(nvkmd_pascal_va);
   if (va == NULL)
      return vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);

   const uint32_t min_align_B = _dev->pdev->bind_align_B;
   assert(util_is_power_of_two_or_zero64(align_B));
   align_B = MAX2(align_B, min_align_B);
   size_B = align64(size_B, align_B);

   assert((fixed_addr == 0) == !(flags & NVKMD_VA_ALLOC_FIXED));

   /* The kext limits the bindings per address space (4096 before 0.9.4, 32768
    * since).  Tiled ranges are only read through bounds-checked image units,
    * and a game with thousands of objects needs the bindings more than the
    * guards.
    */
   const uint32_t live = p_atomic_inc_return(&dev->live_vas);
   if (dev->guard_handle && pte_kind == 0 && live <= (_dev->pdev->kmd_info.has_host_import ? 8192 : 1024) &&
       !(flags & (NVKMD_VA_ALLOC_FIXED | NVKMD_VA_REPLAY | NVKMD_VA_SPARSE)))
      va->guard_B = PASCAL_VA_GUARD_B;

   /* The kext starts large VRAM allocations on these boundaries too, and then
    * maps them with 2 MiB and 64 KiB pages.
    */
   if (!(flags & NVKMD_VA_ALLOC_FIXED)) {
      if (size_B >= (2 << 20))
         align_B = MAX2(align_B, 2 << 20);
      else if (size_B >= (64 << 10))
         align_B = MAX2(align_B, 64 << 10);
   }

   simple_mtx_lock(&dev->heap_mutex);
   result = alloc_heap_addr_locked(dev, log_obj, flags, size_B + va->guard_B,
                                   align_B, fixed_addr, &va->base.addr);
   simple_mtx_unlock(&dev->heap_mutex);
   if (result != VK_SUCCESS) {
      p_atomic_dec(&dev->live_vas);
      FREE(va);
      return result;
   }

   if (va->guard_B &&
       nvkmd_pascal_vm_bind(dev, log_obj, dev->guard_handle, 0, 0,
                            va->base.addr + size_B, va->guard_B) != VK_SUCCESS) {
      free_heap_addr(dev, flags, va->base.addr, size_B + va->guard_B);
      va->guard_B = 0;
      simple_mtx_lock(&dev->heap_mutex);
      result = alloc_heap_addr_locked(dev, log_obj, flags, size_B, align_B,
                                      fixed_addr, &va->base.addr);
      simple_mtx_unlock(&dev->heap_mutex);
      if (result != VK_SUCCESS) {
         p_atomic_dec(&dev->live_vas);
         FREE(va);
         return result;
      }
   }

   /* TODO(uAPI): NVKMD_VA_SPARSE wants unbound pages to read as zero and
    * drop writes (nouveau maps the range with DRM_NOUVEAU_VM_BIND_SPARSE).
    * PascalGPU has no sparse PTE state yet, so unbound pages of a sparse VA
    * simply fault.  Fully-bound sparse resources (sparseBinding) still work.
    */

   va->base.ops = &nvkmd_pascal_va_ops;
   va->base.dev = &dev->base;
   va->base.flags = flags;
   va->base.pte_kind = pte_kind;
   va->base.size_B = size_B;

   *va_out = &va->base;
   return VK_SUCCESS;
}

/* The kernel unbinds and frees at once and does not track which jobs still
 * use a buffer (nouveau keeps BOs alive until their jobs' fences signal, and
 * NVK relies on that), so wait for everything already submitted on this
 * address space before memory leaves it.
 */
static VkResult
nvkmd_pascal_dev_drain(struct nvkmd_pascal_dev *dev)
{
   VkResult result = VK_SUCCESS;
   simple_mtx_lock(&dev->chans_mutex);
   list_for_each_entry(struct nvkmd_pascal_chan, chan, &dev->chans, link) {
      if (chan->retired || chan->error)
         continue;
      const uint64_t seq = p_atomic_read(&chan->submitted);
      result = VK_TIMEOUT;
      for (int tries = 0; tries < 30; tries++) {
         result = nvkmd_pascal_chan_wait(chan, seq, 1000);
         if (result != VK_TIMEOUT)
            break;
      }
      if (result != VK_SUCCESS)
         break;
   }
   simple_mtx_unlock(&dev->chans_mutex);
   return result;
}

static void
nvkmd_pascal_va_free(struct nvkmd_va *_va)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_va->dev);
   struct nvkmd_pascal_va *va = nvkmd_pascal_va(_va);

   /* Drop whatever is still bound in the range (the kernel must accept
    * unbinding pages that are not mapped).  On failure, leak the range.
    */
   const uint64_t span_B = va->base.size_B + va->guard_B;
   VkResult result = nvkmd_pascal_vm_unbind(dev, NULL, va->base.addr, span_B);
   if (result == VK_SUCCESS)
      free_heap_addr(dev, va->base.flags, va->base.addr, span_B);

   p_atomic_dec(&dev->live_vas);
   FREE(va);
}

static VkResult
nvkmd_pascal_va_bind_mem(struct nvkmd_va *_va,
                         struct vk_object_base *log_obj,
                         uint64_t va_offset_B,
                         struct nvkmd_mem *_mem,
                         uint64_t mem_offset_B,
                         uint64_t range_B)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_va->dev);
   struct nvkmd_pascal_mem *mem = nvkmd_pascal_mem(_mem);

   assert(_mem->dev == _va->dev);

   return nvkmd_pascal_vm_bind(dev, log_obj, mem->handle, _va->pte_kind,
                               mem_offset_B, _va->addr + va_offset_B, range_B);
}

static VkResult
nvkmd_pascal_va_unbind(struct nvkmd_va *_va,
                       struct vk_object_base *log_obj,
                       uint64_t va_offset_B,
                       uint64_t range_B)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_va->dev);

   return nvkmd_pascal_vm_unbind(dev, log_obj, _va->addr + va_offset_B, range_B);
}

const struct nvkmd_va_ops nvkmd_pascal_va_ops = {
   .free = nvkmd_pascal_va_free,
   .bind_mem = nvkmd_pascal_va_bind_mem,
   .unbind = nvkmd_pascal_va_unbind,
};
