/*
 * nvkmd/pascal physical device: enumeration over IOKit "PascalGPU" services.
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "util/cache_ops.h"
#include "util/macros.h"
#include "util/os_misc.h"
#include "util/u_memory.h"
#include "vk_log.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

VkResult
nvkmd_pascal_kr_to_vk(int kr, VkResult dflt)
{
   switch (pgpu_kr_class(kr)) {
   case PGPU_KR_OK:
      return VK_SUCCESS;
   case PGPU_KR_NO_MEMORY:
      return VK_ERROR_OUT_OF_DEVICE_MEMORY;
   case PGPU_KR_DEVICE_LOST:
      return VK_ERROR_DEVICE_LOST;
   default:
      return dflt;
   }
}

/* Same tables as nouveau_device.c / nvkmd_nvrm_pdev.c, Pascal subset. */
static uint8_t
pascal_sm_for_chipset(uint16_t chipset)
{
   if (chipset >= 0x132)
      return 61;
   if (chipset >= 0x130)
      return 60;
   return 0;
}

static void
pascal_fill_dev_info(struct nv_device_info *info, const struct pgpu_info *pi)
{
   memset(info, 0, sizeof(*info));

   info->type = NV_DEVICE_TYPE_DIS;
   info->device_id = pi->device_id;
   info->chipset = pi->chipset;

   /* pgpu_info strings are fixed-size and may lack a terminator */
   snprintf(info->device_name, sizeof(info->device_name), "%.*s",
            (int)sizeof(pi->device_name), pi->device_name);
   snprintf(info->chipset_name, sizeof(info->chipset_name), "%.*s",
            (int)sizeof(pi->chip_name), pi->chip_name);
   if (info->device_name[0] == 0)
      snprintf(info->device_name, sizeof(info->device_name),
               "NVIDIA %s", info->chipset_name[0] ? info->chipset_name : "Pascal");

   info->pci.domain = pi->pci_domain;
   info->pci.bus = pi->pci_bus;
   info->pci.dev = pi->pci_dev;
   info->pci.func = pi->pci_func;
   info->pci.revision_id = pi->pci_revision;

   info->sm = pi->sm ? pi->sm : pascal_sm_for_chipset(pi->chipset);

   info->gpc_count = pi->gpc_count;
   info->tpc_count = pi->tpc_count;
   /* GP100 is the only Pascal with 2 SMs per TPC */
   info->mp_per_tpc = pi->chipset == 0x130 ? 2 : 1;
   info->max_warps_per_mp = 64;   /* SM60/61/62 */
   info->max_blocks_per_mp = 32;  /* SM60/61/62 */

   info->has_transfer_queue = false;
   info->has_video = false;
   info->cls_vdec = 0;

   info->nc_atom_size_B = util_cache_granularity();

   info->cls_copy = pi->cls_copy;
   info->cls_eng2d = pi->cls_eng2d;
   info->cls_eng3d = pi->cls_eng3d;
   info->cls_m2mf = pi->cls_m2mf;
   info->cls_compute = pi->cls_compute;
   info->cls_gpfifo = pi->cls_gpfifo;

   info->vram_size_B = pi->vram_size;
   info->bar_size_B = pi->bar1_size;

   /* Shared memory (nouveau_device.c, sm >= 50 && sm < 70) */
   info->sm_smem_size_count = 1;
   info->sm_smem_sizes_kB[0] = (info->sm == 61 || info->sm == 52) ? 96 : 64;
   info->max_smem_per_wg_kB = 48;

   info->has_zcull_info = false;
}

static VkResult
nvkmd_pascal_create_pdev(struct vk_object_base *log_obj,
                         enum nvk_debug debug_flags,
                         pgpu_service_t service,
                         struct nvkmd_pdev **pdev_out)
{
   struct pgpu_info info;
   pgpu_conn_t conn;
   int kr;

   /* The pdev only needs the INFO block; each nvkmd_dev opens its own
    * connection (= its own GPU address space).
    */
   kr = pgpu_open(service, &conn);
   if (kr != 0) {
      return vk_errorf(log_obj, VK_ERROR_INCOMPATIBLE_DRIVER,
                       "PascalGPU: IOServiceOpen failed (0x%x)", kr);
   }

   memset(&info, 0, sizeof(info));
   kr = pgpu_call(conn, PGPU_SEL_INFO, NULL, 0, &info, sizeof(info));
   /* Importing this process's pages and more than 4096 bindings came with
    * kext 0.9.4.  Closing the connection releases the page.
    */
   bool has_host_import = false;
   void *page = NULL;
   if (kr == 0 && posix_memalign(&page, 4096, 4096) == 0) {
      struct pgpu_mem_import_in in = { .addr = (uintptr_t)page, .size = 4096 };
      struct pgpu_mem_new_out out;
      memset(page, 0, 4096);
      has_host_import = pgpu_call(conn, PGPU_SEL_MEM_IMPORT, &in, sizeof(in),
                                  &out, sizeof(out)) == 0;
   }
   /* Copy engine channels came with 0.9.5; older kexts ignore the input */
   struct pgpu_chan_new_in cin = { .flags = ~0u };
   struct pgpu_chan_new_out cout;
   const bool has_copy_chan = kr == 0 &&
      pgpu_call(conn, PGPU_SEL_CHAN_NEW, &cin, sizeof(cin), &cout, sizeof(cout)) ==
      (int)0xe00002c2 /* kIOReturnBadArgument */;
   pgpu_close(conn);
   free(page);
   if (kr != 0) {
      return vk_errorf(log_obj, VK_ERROR_INCOMPATIBLE_DRIVER,
                       "PascalGPU: PGPU_SEL_INFO failed (0x%x)", kr);
   }

   if (info.uapi_version != PGPU_UAPI_VERSION) {
      return vk_errorf(log_obj, VK_ERROR_INCOMPATIBLE_DRIVER,
                       "PascalGPU: kext uAPI version %u, NVK built for %u",
                       info.uapi_version, PGPU_UAPI_VERSION);
   }

   if (info.va_end <= info.va_start ||
       info.va_end - info.va_start < (1ull << 32)) {
      return vk_errorf(log_obj, VK_ERROR_INCOMPATIBLE_DRIVER,
                       "PascalGPU: bad VA range [0x%llx, 0x%llx)",
                       (unsigned long long)info.va_start,
                       (unsigned long long)info.va_end);
   }

   struct nvkmd_pascal_pdev *pdev = CALLOC_STRUCT(nvkmd_pascal_pdev);
   if (pdev == NULL)
      return vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);

   pdev->base.ops = &nvkmd_pascal_pdev_ops;
   pdev->base.debug_flags = debug_flags;
   pdev->info = info;
   pgpu_service_retain(service);
   pdev->service = service;

   pascal_fill_dev_info(&pdev->base.dev_info, &info);
   pdev->base.dev_info.has_transfer_queue = has_copy_chan;

   if (pdev->base.dev_info.sm == 0 || pdev->base.dev_info.cls_eng3d == 0 ||
       pdev->base.dev_info.cls_compute == 0) {
      VkResult result =
         vk_errorf(log_obj, VK_ERROR_INCOMPATIBLE_DRIVER,
                   "PascalGPU: unsupported chipset 0x%x (sm %u, 3d 0x%x, "
                   "compute 0x%x)", info.chipset, info.sm, info.cls_eng3d,
                   info.cls_compute);
      nvkmd_pdev_destroy(&pdev->base);
      return result;
   }

   if (pdev->base.dev_info.gpc_count == 0 || pdev->base.dev_info.tpc_count == 0) {
      /* GP108: 1 GPC / 3 TPC.  Only used for occupancy heuristics. */
      fprintf(stderr, "nvk/pascal: kext reports %u GPC / %u TPC; assuming 1/3\n",
              info.gpc_count, info.tpc_count);
      pdev->base.dev_info.gpc_count = 1;
      pdev->base.dev_info.tpc_count = 3;
   }

   pdev->base.kmd_info = (struct nvkmd_info) {
      .has_dma_buf = false,
      .has_get_vram_used = false,
      .has_alloc_tiled = false,
      .has_map_fixed = false,
      .has_overmap = false,
      .has_compression = (info.caps & PGPU_CAP_COMPRESSION) != 0,
      .has_host_import = has_host_import,
   };

   uint64_t os_page_size;
   os_get_page_size(&os_page_size);
   assert(os_page_size <= UINT32_MAX);
   pdev->base.bind_align_B = MAX2(os_page_size, 4096);

   pdev->sync_type = nvkmd_pascal_sync_get_type();
   pdev->sync_types[0] = &pdev->sync_type;
   pdev->sync_types[1] = NULL;
   pdev->base.sync_types = pdev->sync_types;

   if (pgpu_trace_enabled() || (debug_flags & NVK_DEBUG_VM)) {
      fprintf(stderr, "nvk/pascal: %s (%s) %04x:%04x chipset 0x%x sm %u, "
              "%u GPC/%u TPC, VRAM %llu MiB, BAR1 %llu MiB, "
              "VA [0x%llx, 0x%llx), classes 3d %04x cp %04x ce %04x "
              "m2mf %04x 2d %04x gpfifo %04x\n",
              pdev->base.dev_info.device_name,
              pdev->base.dev_info.chipset_name,
              info.vendor_id, info.device_id, info.chipset,
              pdev->base.dev_info.sm, pdev->base.dev_info.gpc_count,
              pdev->base.dev_info.tpc_count,
              (unsigned long long)(info.vram_size >> 20),
              (unsigned long long)(info.bar1_size >> 20),
              (unsigned long long)info.va_start,
              (unsigned long long)info.va_end,
              info.cls_eng3d, info.cls_compute, info.cls_copy,
              info.cls_m2mf, info.cls_eng2d, info.cls_gpfifo);
   }

   *pdev_out = &pdev->base;
   return VK_SUCCESS;
}

VkResult
nvkmd_pascal_enum_pdev(struct vk_object_base *log_obj,
                       enum nvk_debug debug_flags,
                       nvkmd_enum_pdev_visitor visitor,
                       void *arg, uint32_t *found_out)
{
   pgpu_service_t services[PGPU_MAX_SERVICES];
   VkResult result = VK_SUCCESS;
   uint32_t found = 0;

   const unsigned n = pgpu_enum_services(services, ARRAY_SIZE(services));

   unsigned i;
   for (i = 0; i < n; i++) {
      struct nvkmd_pdev *pdev = NULL;
      result = nvkmd_pascal_create_pdev(log_obj, debug_flags, services[i], &pdev);
      if (result == VK_ERROR_INCOMPATIBLE_DRIVER) {
         result = VK_SUCCESS;
         continue;
      }
      if (result != VK_SUCCESS)
         break;

      found++;

      /* The visitor owns pdev from here on (it destroys it on failure) */
      result = visitor(pdev, arg);
      if (result == VK_ERROR_INCOMPATIBLE_DRIVER) {
         result = VK_SUCCESS;
         continue;
      }
      if (result != VK_SUCCESS)
         break;
   }

   for (unsigned j = 0; j < n; j++)
      pgpu_service_release(services[j]);

   if (found_out)
      *found_out = found;
   return result;
}

static void
nvkmd_pascal_pdev_destroy(struct nvkmd_pdev *_pdev)
{
   struct nvkmd_pascal_pdev *pdev = nvkmd_pascal_pdev(_pdev);

   pgpu_service_release(pdev->service);
   FREE(pdev);
}

static uint64_t
nvkmd_pascal_pdev_get_vram_used(struct nvkmd_pdev *pdev)
{
   /* has_get_vram_used == false; not called */
   return 0;
}

const struct nvkmd_pdev_ops nvkmd_pascal_pdev_ops = {
   .destroy = nvkmd_pascal_pdev_destroy,
   .get_vram_used = nvkmd_pascal_pdev_get_vram_used,
   .get_drm_primary_fd = NULL,
   .create_dev = nvkmd_pascal_create_dev,
};
