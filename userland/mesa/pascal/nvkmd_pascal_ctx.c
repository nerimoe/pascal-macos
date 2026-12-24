/*
 * nvkmd/pascal contexts.
 *
 * Exec contexts own one PascalGPU channel (PASCAL_CHANNEL_GPFIFO_A with all
 * GR subchannels).  GPFIFO entries are batched into one PGPU_SEL_EXEC (up to
 * PGPU_EXEC_MAX entries); every EXEC returns a per-channel sequence number
 * that the kernel releases (with WFI) after the batch.  vk_sync signals are
 * (channel, seq) points; waits on other channels are resolved on the CPU
 * with PGPU_SEL_WAIT before the dependent work is submitted.
 *
 * Bind contexts are synchronous: waits block on the CPU, binds go straight
 * to PGPU_SEL_VM_BIND/UNBIND, signals are CPU signals.
 *
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "nv_push.h"
#include "util/os_time.h"
#include "util/u_atomic.h"
#include "util/u_memory.h"
#include "vk_log.h"
#include "vk_sync.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

/*
 * Channel records
 */

struct nvkmd_pascal_chan *
nvkmd_pascal_chan_create(struct nvkmd_pascal_dev *dev, uint32_t id)
{
   struct nvkmd_pascal_chan *chan = CALLOC_STRUCT(nvkmd_pascal_chan);
   if (chan == NULL)
      return NULL;

   chan->dev = dev;
   chan->id = id;

   simple_mtx_lock(&dev->chans_mutex);
   list_addtail(&chan->link, &dev->chans);
   simple_mtx_unlock(&dev->chans_mutex);

   return chan;
}

static void
atomic_max_u64(uint64_t *p, uint64_t v)
{
   uint64_t cur = p_atomic_read(p);
   while (cur < v) {
      uint64_t prev = p_atomic_cmpxchg(p, cur, v);
      if (prev == cur)
         break;
      cur = prev;
   }
}

static VkResult
chan_kernel_wait(struct nvkmd_pascal_chan *chan, uint64_t seq,
                 uint32_t timeout_ms)
{
   struct pgpu_wait_in in = {
      .chan = chan->id,
      .timeout_ms = timeout_ms,
      .seq = seq,
   };
   struct pgpu_wait_out out = { 0 };

   int kr = nvkmd_pascal_call(chan->dev, PGPU_SEL_WAIT, &in, sizeof(in),
                              &out, sizeof(out));
   if (kr != 0) {
      if (p_atomic_read(&chan->retired))
         return VK_SUCCESS;
      fprintf(stderr, "nvk/pascal: PGPU_SEL_WAIT(chan %u, seq %" PRIu64
              ") failed: 0x%x\n", chan->id, seq, kr);
      return nvkmd_pascal_kr_to_vk(kr, VK_ERROR_DEVICE_LOST);
   }

   atomic_max_u64(&chan->completed, out.completed);

   switch (out.status) {
   case 0:
      atomic_max_u64(&chan->completed, seq);
      return VK_SUCCESS;
   case 1:
      return VK_TIMEOUT;
   default:
      if (!chan->error) {
         fprintf(stderr, "nvk/pascal: channel %u error (status %u, completed "
                 "%" PRIu64 ", waiting for %" PRIu64 ")\n", chan->id,
                 out.status, out.completed, seq);
      }
      chan->error = true;
      return VK_ERROR_DEVICE_LOST;
   }
}

bool
nvkmd_pascal_chan_done(struct nvkmd_pascal_chan *chan, uint64_t seq, bool poll)
{
   if (seq == 0 || p_atomic_read(&chan->completed) >= seq ||
       p_atomic_read(&chan->retired))
      return true;

   if (!poll)
      return false;

   return chan_kernel_wait(chan, seq, 0) == VK_SUCCESS;
}

VkResult
nvkmd_pascal_chan_wait(struct nvkmd_pascal_chan *chan, uint64_t seq,
                       uint32_t timeout_ms)
{
   if (nvkmd_pascal_chan_done(chan, seq, false))
      return VK_SUCCESS;
   if (chan->error)
      return VK_ERROR_DEVICE_LOST;

   return chan_kernel_wait(chan, seq, timeout_ms);
}

VkResult
nvkmd_pascal_chan_wait_forever(struct nvkmd_pascal_chan *chan, uint64_t seq,
                               struct vk_object_base *log_obj)
{
   const int64_t t0 = os_time_get_nano();
   bool warned = false;

   for (;;) {
      VkResult result = nvkmd_pascal_chan_wait(chan, seq, 1000);
      if (result == VK_SUCCESS)
         return VK_SUCCESS;
      if (result != VK_TIMEOUT)
         return vk_errorf(log_obj, result, "PascalGPU channel %u failed "
                          "waiting for seq %" PRIu64, chan->id, seq);

      if (!warned && os_time_get_nano() - t0 > 10ll * 1000000000ll) {
         fprintf(stderr, "nvk/pascal: channel %u: still waiting for seq %"
                 PRIu64 " after 10 s (completed %" PRIu64 ")\n", chan->id,
                 seq, (uint64_t)p_atomic_read(&chan->completed));
         warned = true;
      }
   }
}

/*
 * Exec context
 */

static VkResult
exec_ctx_open_chan(struct nvkmd_pascal_exec_ctx *ctx,
                   struct vk_object_base *log_obj);

static VkResult
exec_ctx_submit(struct nvkmd_pascal_exec_ctx *ctx,
                struct vk_object_base *log_obj,
                uint64_t *seq_out)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(ctx->base.dev);
   struct pgpu_exec_out out = { 0 };

   if (ctx->chan->error)
      return vk_error(log_obj, VK_ERROR_DEVICE_LOST);

   ctx->req.chan = ctx->chan->id;
   const uint32_t count = ctx->req.count;
   simple_mtx_lock(&dev->submit_mutex);
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_EXEC, &ctx->req, sizeof(ctx->req),
                              &out, sizeof(out));
   ctx->req.count = 0;
   if (kr == 0)
      atomic_max_u64(&ctx->chan->submitted, out.seq);
   simple_mtx_unlock(&dev->submit_mutex);
   if (kr != 0) {
      return vk_errorf(log_obj, nvkmd_pascal_kr_to_vk(kr, VK_ERROR_DEVICE_LOST),
                       "PGPU_SEL_EXEC(chan %u, %u entries) failed: 0x%x",
                       ctx->chan->id, count, kr);
   }

   if (seq_out)
      *seq_out = out.seq;

   if (unlikely(pgpu_trace_enabled()))
      fprintf(stderr, "nvk/pascal: chan %u exec %u -> seq %" PRIu64 "\n",
              ctx->chan->id, count, out.seq);

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_exec_ctx_flush(struct nvkmd_ctx *_ctx,
                            struct vk_object_base *log_obj)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);

   if (ctx->req.count == 0)
      return VK_SUCCESS;

   return exec_ctx_submit(ctx, log_obj, NULL);
}

static void
exec_ctx_append(struct nvkmd_pascal_exec_ctx *ctx, uint64_t addr,
                uint32_t size_B, bool no_prefetch)
{
   assert(ctx->req.count < PGPU_EXEC_MAX);
   assert(addr % 4 == 0 && size_B % 4 == 0);
   assert(size_B / 4 < (1u << 21));

   ctx->req.entries[ctx->req.count++] = (struct pgpu_exec_entry) {
      .va = addr,
      .dwords = size_B / 4,
      .flags = no_prefetch ? 1u : 0u,
   };
}

static VkResult
nvkmd_pascal_exec_ctx_exec(struct nvkmd_ctx *_ctx,
                           struct vk_object_base *log_obj,
                           uint32_t exec_count,
                           const struct nvkmd_ctx_exec *execs)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);

   VkResult opened = exec_ctx_open_chan(ctx, log_obj);
   if (opened != VK_SUCCESS)
      return opened;

   for (uint32_t i = 0; i < exec_count; i++) {
      const bool group_start = i == 0 || !execs[i - 1].incomplete;
      if (group_start) {
         /* An incomplete push and the one completing it must go in the
          * same EXEC.
          */
         uint32_t group = 1;
         for (uint32_t j = i; j < exec_count && execs[j].incomplete; j++) {
            assert(j < exec_count - 1);
            group++;
         }
         assert(group <= PGPU_EXEC_MAX);

         if (ctx->req.count + group > PGPU_EXEC_MAX) {
            VkResult result = exec_ctx_submit(ctx, log_obj, NULL);
            if (result != VK_SUCCESS)
               return result;
         }
      }

      if (execs[i].size_B == 0)
         continue;

      if (execs[i].size_B / 4 >= (1u << 21)) {
         return vk_errorf(log_obj, VK_ERROR_UNKNOWN,
                          "push of %u B exceeds the GPFIFO entry limit",
                          execs[i].size_B);
      }

      exec_ctx_append(ctx, execs[i].addr, execs[i].size_B,
                      execs[i].no_prefetch);
   }

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_exec_ctx_wait(struct nvkmd_ctx *_ctx,
                           struct vk_object_base *log_obj,
                           uint32_t wait_count,
                           const struct vk_sync_wait *waits)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);

   VkResult opened = exec_ctx_open_chan(ctx, log_obj);
   if (opened != VK_SUCCESS)
      return opened;

   return nvkmd_pascal_sync_wait_for_gpu(ctx->chan, log_obj,
                                         wait_count, waits);
}

static VkResult
nvkmd_pascal_exec_ctx_signal(struct nvkmd_ctx *_ctx,
                             struct vk_object_base *log_obj,
                             uint32_t signal_count,
                             const struct vk_sync_signal *signals)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);
   uint64_t seq;

   VkResult opened = exec_ctx_open_chan(ctx, log_obj);
   if (opened != VK_SUCCESS)
      return opened;

   if (ctx->req.count > 0) {
      VkResult result = exec_ctx_submit(ctx, log_obj, &seq);
      if (result != VK_SUCCESS)
         return result;
   } else {
      /* Nothing new: the last EXEC's fence already covers all prior work */
      seq = p_atomic_read(&ctx->chan->submitted);
   }

   for (uint32_t i = 0; i < signal_count; i++) {
      if (vk_sync_as_nvkmd_pascal_sync(signals[i].sync) == NULL) {
         return vk_errorf(log_obj, VK_ERROR_UNKNOWN,
                          "nvk/pascal: GPU signal of a foreign vk_sync type");
      }

      if (seq == 0) {
         /* Nothing was ever submitted on this channel */
         nvkmd_pascal_sync_cpu_signal(signals[i].sync, signals[i].signal_value);
      } else {
         nvkmd_pascal_sync_add_point(signals[i].sync, signals[i].signal_value,
                                     ctx->chan, seq);
      }
   }

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_exec_ctx_sync(struct nvkmd_ctx *_ctx,
                           struct vk_object_base *log_obj)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);

   if (ctx->chan == NULL)
      return VK_SUCCESS;

   VkResult result = nvkmd_pascal_exec_ctx_flush(&ctx->base, log_obj);
   if (result != VK_SUCCESS)
      return result;

   const uint64_t seq = p_atomic_read(&ctx->chan->submitted);
   if (seq != 0) {
      result = nvkmd_pascal_chan_wait_forever(ctx->chan, seq, log_obj);
      if (result != VK_SUCCESS)
         return result;
   }

   if (ctx->chan->error)
      return vk_error(log_obj, VK_ERROR_DEVICE_LOST);

   return VK_SUCCESS;
}

/* PascalGPU leaves subchannel binding to user space.  NVK only binds 3D and
 * compute itself (nvk_push_{draw,dispatch}_state_init), so bind all five GR
 * subchannels at the front of the channel, in NVK's subchannel layout.
 */
static VkResult
exec_ctx_bind_subchannels(struct nvkmd_pascal_exec_ctx *ctx,
                          struct vk_object_base *log_obj, bool copy_only)
{
   const struct nv_device_info *info = &ctx->base.dev->pdev->dev_info;

   const char *e = getenv("PGPU_NO_SET_OBJECT");
   if (e && e[0] == '1')
      return VK_SUCCESS;

   const struct {
      int subc;
      uint16_t cls;
   } objs[] = {
      { SUBC_NV9097, info->cls_eng3d },
      { SUBC_NV90C0, info->cls_compute },
      { SUBC_NV9039, info->cls_m2mf },
      { SUBC_NV902D, info->cls_eng2d },
      { SUBC_NV90B5, info->cls_copy },
   };

   void *map;
   VkResult result = nvkmd_dev_alloc_mapped_mem(ctx->base.dev, log_obj,
                                                4096, 0, NVKMD_MEM_GART,
                                                NVKMD_MEM_MAP_WR,
                                                &ctx->init_push);
   if (result != VK_SUCCESS)
      return result;
   map = ctx->init_push->map;

   uint32_t *dw = map;
   uint32_t n = 0;
   for (unsigned i = 0; i < ARRAY_SIZE(objs); i++) {
      if (objs[i].cls == 0 || (copy_only && objs[i].subc != SUBC_NV90B5))
         continue;
      /* SET_OBJECT is method 0x0000 on every class: class_id[15:0],
       * engine_id[20:16] = 0.
       */
      dw[n++] = NVC0_FIFO_PKHDR_SQ(objs[i].subc, 0x0000, 1);
      dw[n++] = objs[i].cls;
   }

   if (n > 0)
      exec_ctx_append(ctx, ctx->init_push->va->addr, n * 4, false);

   return VK_SUCCESS;
}

/* GR channels have 3D, compute, M2MF, 2D and copy.  The transfer queue gets
 * the async copy engine if it can.  It and NVK's upload queue get their
 * channel once they are used: every process with a Vulkan device has both,
 * few use them, and the kext has 127 channels.
 */
static VkResult
exec_ctx_open_chan(struct nvkmd_pascal_exec_ctx *ctx,
                   struct vk_object_base *log_obj)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(ctx->base.dev);
   if (ctx->chan != NULL)
      return VK_SUCCESS;

   struct pgpu_chan_new_out out = { 0 };
   const struct pgpu_chan_new_in in = { .flags = PGPU_CHAN_COPY };
   const bool copy_only = ctx->async &&
      nvkmd_pascal_call(dev, PGPU_SEL_CHAN_NEW, &in, sizeof(in),
                        &out, sizeof(out)) == 0;
   int kr = copy_only ? 0 : nvkmd_pascal_call(dev, PGPU_SEL_CHAN_NEW, NULL, 0,
                                              &out, sizeof(out));
   if (kr != 0) {
      return vk_errorf(log_obj, nvkmd_pascal_kr_to_vk(kr, VK_ERROR_TOO_MANY_OBJECTS),
                       "PGPU_SEL_CHAN_NEW failed: 0x%x", kr);
   }

   VkResult result = VK_SUCCESS;
   ctx->chan = nvkmd_pascal_chan_create(dev, out.chan);
   if (ctx->chan == NULL)
      result = vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);
   else
      result = exec_ctx_bind_subchannels(ctx, log_obj, copy_only);
   if (result != VK_SUCCESS) {
      struct pgpu_handle h = { .handle = out.chan };
      nvkmd_pascal_call(dev, PGPU_SEL_CHAN_FREE, &h, sizeof(h), NULL, 0);
      if (ctx->chan != NULL)
         p_atomic_set(&ctx->chan->retired, true);
      ctx->chan = NULL;
   }
   return result;
}

static VkResult
nvkmd_pascal_create_exec_ctx(struct nvkmd_dev *_dev,
                             struct vk_object_base *log_obj,
                             enum nvkmd_engines engines,
                             struct nvkmd_ctx **ctx_out)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_dev);
   VkResult result;

   if (engines & NVKMD_ENGINE_VDEC)
      return vk_error(log_obj, VK_ERROR_FEATURE_NOT_PRESENT);

   struct nvkmd_pascal_exec_ctx *ctx = CALLOC_STRUCT(nvkmd_pascal_exec_ctx);
   if (ctx == NULL)
      return vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);

   ctx->base.ops = &nvkmd_pascal_exec_ctx_ops;
   ctx->base.dev = &dev->base;

   ctx->async = engines == (NVKMD_ENGINE_COPY | NVKMD_ENGINE_ASYNC);
   if (engines & ~(NVKMD_ENGINE_COPY | NVKMD_ENGINE_ASYNC)) {
      result = exec_ctx_open_chan(ctx, log_obj);
      if (result != VK_SUCCESS) {
         FREE(ctx);
         return result;
      }
   }

   *ctx_out = &ctx->base;
   return VK_SUCCESS;
}

static void
nvkmd_pascal_exec_ctx_destroy(struct nvkmd_ctx *_ctx)
{
   struct nvkmd_pascal_exec_ctx *ctx = nvkmd_pascal_exec_ctx(_ctx);
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(ctx->base.dev);

   if (ctx->chan == NULL) {
      FREE(ctx);
      return;
   }

   /* Let the channel drain so outstanding sync points stay meaningful
    * (they read as signaled once the record is retired).
    */
   if (nvkmd_pascal_exec_ctx_sync(&ctx->base, NULL) != VK_SUCCESS)
      fprintf(stderr, "nvk/pascal: channel %u did not drain before free\n",
              ctx->chan->id);

   struct pgpu_handle h = { .handle = ctx->chan->id };
   simple_mtx_lock(&dev->submit_mutex);
   int kr = nvkmd_pascal_call(dev, PGPU_SEL_CHAN_FREE, &h, sizeof(h), NULL, 0);
   if (kr != 0)
      fprintf(stderr, "nvk/pascal: PGPU_SEL_CHAN_FREE(%u) failed: 0x%x\n",
              ctx->chan->id, kr);
   p_atomic_set(&ctx->chan->retired, true);
   simple_mtx_unlock(&dev->submit_mutex);

   if (ctx->init_push != NULL)
      nvkmd_mem_unref(ctx->init_push);

   FREE(ctx);
}

const struct nvkmd_ctx_ops nvkmd_pascal_exec_ctx_ops = {
   .destroy = nvkmd_pascal_exec_ctx_destroy,
   .wait = nvkmd_pascal_exec_ctx_wait,
   .exec = nvkmd_pascal_exec_ctx_exec,
   .signal = nvkmd_pascal_exec_ctx_signal,
   .flush = nvkmd_pascal_exec_ctx_flush,
   .sync = nvkmd_pascal_exec_ctx_sync,
};

/*
 * Bind context (synchronous)
 */

static VkResult
nvkmd_pascal_create_bind_ctx(struct nvkmd_dev *_dev,
                             struct vk_object_base *log_obj,
                             struct nvkmd_ctx **ctx_out)
{
   struct nvkmd_pascal_bind_ctx *ctx = CALLOC_STRUCT(nvkmd_pascal_bind_ctx);
   if (ctx == NULL)
      return vk_error(log_obj, VK_ERROR_OUT_OF_HOST_MEMORY);

   ctx->base.ops = &nvkmd_pascal_bind_ctx_ops;
   ctx->base.dev = _dev;

   *ctx_out = &ctx->base;
   return VK_SUCCESS;
}

static void
nvkmd_pascal_bind_ctx_destroy(struct nvkmd_ctx *_ctx)
{
   FREE(nvkmd_pascal_bind_ctx(_ctx));
}

static VkResult
nvkmd_pascal_bind_ctx_wait(struct nvkmd_ctx *_ctx,
                           struct vk_object_base *log_obj,
                           uint32_t wait_count,
                           const struct vk_sync_wait *waits)
{
   /* Binds execute immediately, so their waits must be complete first */
   return nvkmd_pascal_sync_wait_for_gpu(NULL, log_obj, wait_count, waits);
}

static VkResult
nvkmd_pascal_bind_ctx_bind(struct nvkmd_ctx *_ctx,
                           struct vk_object_base *log_obj,
                           uint32_t bind_count,
                           const struct nvkmd_ctx_bind *binds)
{
   struct nvkmd_pascal_dev *dev = nvkmd_pascal_dev(_ctx->dev);

   for (uint32_t i = 0; i < bind_count; i++) {
      const struct nvkmd_ctx_bind *b = &binds[i];
      const uint64_t va = b->va->addr + b->va_offset_B;
      VkResult result;

      if (b->op == NVKMD_BIND_OP_BIND) {
         result = nvkmd_pascal_vm_bind(dev, log_obj,
                                       nvkmd_pascal_mem(b->mem)->handle,
                                       b->va->pte_kind, b->mem_offset_B,
                                       va, b->range_B);
      } else {
         result = nvkmd_pascal_vm_unbind(dev, log_obj, va, b->range_B);
      }
      if (result != VK_SUCCESS)
         return result;
   }

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_bind_ctx_signal(struct nvkmd_ctx *_ctx,
                             struct vk_object_base *log_obj,
                             uint32_t signal_count,
                             const struct vk_sync_signal *signals)
{
   for (uint32_t i = 0; i < signal_count; i++) {
      if (vk_sync_as_nvkmd_pascal_sync(signals[i].sync) == NULL) {
         return vk_errorf(log_obj, VK_ERROR_UNKNOWN,
                          "nvk/pascal: signal of a foreign vk_sync type");
      }
      nvkmd_pascal_sync_cpu_signal(signals[i].sync, signals[i].signal_value);
   }
   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_bind_ctx_flush(struct nvkmd_ctx *ctx,
                            struct vk_object_base *log_obj)
{
   return VK_SUCCESS;
}

const struct nvkmd_ctx_ops nvkmd_pascal_bind_ctx_ops = {
   .destroy = nvkmd_pascal_bind_ctx_destroy,
   .wait = nvkmd_pascal_bind_ctx_wait,
   .bind = nvkmd_pascal_bind_ctx_bind,
   .signal = nvkmd_pascal_bind_ctx_signal,
   .flush = nvkmd_pascal_bind_ctx_flush,
   .sync = nvkmd_pascal_bind_ctx_flush,
};

VkResult
nvkmd_pascal_create_ctx(struct nvkmd_dev *dev,
                        struct vk_object_base *log_obj,
                        enum nvkmd_engines engines,
                        struct nvkmd_ctx **ctx_out)
{
   if (engines == NVKMD_ENGINE_BIND) {
      return nvkmd_pascal_create_bind_ctx(dev, log_obj, ctx_out);
   } else {
      assert(!(engines & NVKMD_ENGINE_BIND));
      return nvkmd_pascal_create_exec_ctx(dev, log_obj, engines, ctx_out);
   }
}
