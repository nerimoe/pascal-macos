/*
 * nvkmd/pascal vk_sync type: binary + timeline semaphores backed by
 * (channel, seq) points of PascalGPU channels.
 *
 * A sync keeps the value known to be reached plus a list of outstanding GPU
 * points "value V is reached when seq S on channel C completes".  Points are
 * reaped against the channel's cached completed seq, refreshed with
 * PGPU_SEL_WAIT (timeout 0).  CPU waits block in PGPU_SEL_WAIT on a point
 * that satisfies the wait, or on a condition variable while only a CPU
 * signal can satisfy it.
 *
 * Modelled on NullMoth's nvkmd_nvrm_sync.c (G-SUB variant).  The type has no
 * WAIT_BEFORE_SIGNAL, so vk_device runs in ASSISTED timeline mode: the
 * runtime only hands us waits whose signal is already pending, which keeps
 * the CPU-side waits in nvkmd_pascal_sync_wait_for_gpu() deadlock-free.
 *
 * SPDX-License-Identifier: MIT
 */
#include "nvkmd_pascal.h"

#include "util/os_time.h"
#include "util/u_atomic.h"
#include "vk_device.h"
#include "vk_log.h"

#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* One lock for all pascal syncs: points of one sync may name channels of
 * several contexts, and operations are short.
 */
static pthread_mutex_t pascal_sync_mtx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pascal_sync_cond = PTHREAD_COND_INITIALIZER;

static inline struct nvkmd_pascal_sync *
to_pascal_sync(struct vk_sync *sync)
{
   assert(sync->type->finish == nvkmd_pascal_sync_finish);
   return container_of(sync, struct nvkmd_pascal_sync, base);
}

static inline bool
sync_is_binary(const struct nvkmd_pascal_sync *s)
{
   return !(s->base.flags & VK_SYNC_IS_TIMELINE);
}

/* Must hold pascal_sync_mtx.  Folds completed points into s->value. */
static void
sync_reap_locked(struct nvkmd_pascal_sync *s, bool poll)
{
   uint32_t k = 0;
   for (uint32_t i = 0; i < s->point_count; i++) {
      const struct nvkmd_pascal_sync_point p = s->points[i];
      if (nvkmd_pascal_chan_done(p.chan, p.seq, poll)) {
         if (p.value > s->value)
            s->value = p.value;
      } else {
         s->points[k++] = p;
      }
   }
   s->point_count = k;
}

static VkResult
nvkmd_pascal_sync_init(struct vk_device *device, struct vk_sync *vs,
                       uint64_t initial_value)
{
   struct nvkmd_pascal_sync *s = to_pascal_sync(vs);

   s->value = sync_is_binary(s) ? (initial_value != 0) : initial_value;
   s->pending = s->value;
   s->point_count = 0;
   s->point_cap = 0;
   s->points = NULL;

   return VK_SUCCESS;
}

void
nvkmd_pascal_sync_finish(struct vk_device *device, struct vk_sync *vs)
{
   struct nvkmd_pascal_sync *s = to_pascal_sync(vs);

   free(s->points);
   s->points = NULL;
   s->point_count = s->point_cap = 0;
}

void
nvkmd_pascal_sync_add_point(struct vk_sync *vs, uint64_t value,
                            struct nvkmd_pascal_chan *chan, uint64_t seq)
{
   struct nvkmd_pascal_sync *s = vk_sync_as_nvkmd_pascal_sync(vs);
   if (s == NULL)
      return;

   pthread_mutex_lock(&pascal_sync_mtx);

   if (sync_is_binary(s)) {
      /* A binary signal replaces whatever state the payload had */
      s->value = 0;
      s->point_count = 0;
      value = 1;
   } else {
      sync_reap_locked(s, false);
   }

   /* A later point on the same channel with a value at least as high makes
    * earlier ones redundant only for waits; keep it simple and append.
    */
   if (s->point_count == s->point_cap) {
      uint32_t cap = MAX2(8, s->point_cap * 2);
      struct nvkmd_pascal_sync_point *p =
         realloc(s->points, cap * sizeof(*p));
      if (p == NULL) {
         /* Out of memory: fall back to waiting for the point right now */
         pthread_mutex_unlock(&pascal_sync_mtx);
         nvkmd_pascal_chan_wait_forever(chan, seq, NULL);
         pthread_mutex_lock(&pascal_sync_mtx);
         if (value > s->value)
            s->value = value;
         goto out;
      }
      s->points = p;
      s->point_cap = cap;
   }
   s->points[s->point_count++] = (struct nvkmd_pascal_sync_point) {
      .chan = chan,
      .seq = seq,
      .value = value,
   };

out:
   if (value > s->pending)
      s->pending = value;
   pthread_cond_broadcast(&pascal_sync_cond);
   pthread_mutex_unlock(&pascal_sync_mtx);
}

void
nvkmd_pascal_sync_cpu_signal(struct vk_sync *vs, uint64_t value)
{
   struct nvkmd_pascal_sync *s = vk_sync_as_nvkmd_pascal_sync(vs);
   if (s == NULL)
      return;

   pthread_mutex_lock(&pascal_sync_mtx);
   if (sync_is_binary(s)) {
      s->value = 1;
      s->point_count = 0;
   } else if (value > s->value) {
      s->value = value;
   }
   if (s->value > s->pending)
      s->pending = s->value;
   pthread_cond_broadcast(&pascal_sync_cond);
   pthread_mutex_unlock(&pascal_sync_mtx);
}

static VkResult
nvkmd_pascal_sync_signal(struct vk_device *device, struct vk_sync *vs,
                         uint64_t value)
{
   nvkmd_pascal_sync_cpu_signal(vs, value);
   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_sync_get_value(struct vk_device *device, struct vk_sync *vs,
                            uint64_t *value)
{
   struct nvkmd_pascal_sync *s = to_pascal_sync(vs);

   pthread_mutex_lock(&pascal_sync_mtx);
   sync_reap_locked(s, true);
   *value = s->value;
   pthread_mutex_unlock(&pascal_sync_mtx);

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_sync_reset(struct vk_device *device, struct vk_sync *vs)
{
   struct nvkmd_pascal_sync *s = to_pascal_sync(vs);

   pthread_mutex_lock(&pascal_sync_mtx);
   s->value = 0;
   s->pending = 0;
   s->point_count = 0;
   pthread_mutex_unlock(&pascal_sync_mtx);

   return VK_SUCCESS;
}

static VkResult
nvkmd_pascal_sync_move(struct vk_device *device, struct vk_sync *dst,
                       struct vk_sync *src)
{
   struct nvkmd_pascal_sync *d = to_pascal_sync(dst);
   struct nvkmd_pascal_sync *s = to_pascal_sync(src);

   pthread_mutex_lock(&pascal_sync_mtx);

   free(d->points);
   d->value = s->value;
   d->pending = s->pending;
   d->points = s->points;
   d->point_count = s->point_count;
   d->point_cap = s->point_cap;

   s->value = 0;
   s->pending = 0;
   s->points = NULL;
   s->point_count = 0;
   s->point_cap = 0;

   pthread_cond_broadcast(&pascal_sync_cond);
   pthread_mutex_unlock(&pascal_sync_mtx);

   return VK_SUCCESS;
}

/* Waits on pascal_sync_cond for at most timeout_ns; must hold the mutex. */
static void
cond_wait_locked(uint64_t timeout_ns)
{
#ifdef __APPLE__
   struct timespec rel = {
      .tv_sec = timeout_ns / 1000000000ull,
      .tv_nsec = timeout_ns % 1000000000ull,
   };
   pthread_cond_timedwait_relative_np(&pascal_sync_cond, &pascal_sync_mtx, &rel);
#else
   struct timespec abs;
   clock_gettime(CLOCK_REALTIME, &abs);
   uint64_t ns = abs.tv_nsec + timeout_ns;
   abs.tv_sec += ns / 1000000000ull;
   abs.tv_nsec = ns % 1000000000ull;
   pthread_cond_timedwait(&pascal_sync_cond, &pascal_sync_mtx, &abs);
#endif
}

static VkResult
pascal_sync_wait(uint32_t wait_count, const struct vk_sync_wait *waits,
                 enum vk_sync_wait_flags flags, uint64_t abs_timeout_ns,
                 struct vk_object_base *log_obj)
{
   const bool any = flags & VK_SYNC_WAIT_ANY;
   const bool pending = flags & VK_SYNC_WAIT_PENDING;

   for (;;) {
      uint32_t done = 0;
      uint32_t candidates = 0;
      struct nvkmd_pascal_chan *wchan = NULL;
      uint64_t wseq = 0;

      pthread_mutex_lock(&pascal_sync_mtx);
      for (uint32_t i = 0; i < wait_count; i++) {
         struct nvkmd_pascal_sync *s =
            vk_sync_as_nvkmd_pascal_sync(waits[i].sync);
         if (s == NULL) {
            /* Not ours (should not happen: we expose a single type) */
            done++;
            continue;
         }

         const uint64_t want = sync_is_binary(s) ? 1 : waits[i].wait_value;
         sync_reap_locked(s, !pending);
         if ((pending ? s->pending : s->value) >= want) {
            done++;
            continue;
         }
         if (pending)
            continue;

         /* The earliest point that satisfies this wait */
         for (uint32_t p = 0; p < s->point_count; p++) {
            const struct nvkmd_pascal_sync_point *pt = &s->points[p];
            if (pt->value < want)
               continue;
            if (wchan == NULL || (pt->chan == wchan && pt->seq < wseq)) {
               wchan = pt->chan;
               wseq = pt->seq;
            }
            candidates++;
            break;
         }
      }

      const bool satisfied = any ? (done > 0 || wait_count == 0)
                                 : done == wait_count;
      if (satisfied) {
         pthread_mutex_unlock(&pascal_sync_mtx);
         return VK_SUCCESS;
      }

      const uint64_t now = os_time_get_nano();
      if (now >= abs_timeout_ns) {
         pthread_mutex_unlock(&pascal_sync_mtx);
         return VK_TIMEOUT;
      }
      const uint64_t left_ns = abs_timeout_ns - now;

      if (wchan == NULL) {
         /* Only a CPU signal or a not-yet-submitted GPU signal can help */
         cond_wait_locked(MIN2(left_ns, 5000000ull));
         pthread_mutex_unlock(&pascal_sync_mtx);
         continue;
      }
      pthread_mutex_unlock(&pascal_sync_mtx);

      /* With several candidates (or ANY), wait in short slices so that
       * another channel or a CPU signal is noticed promptly.
       */
      uint64_t slice_ms = (any || candidates > 1) ? 2 : 1000;
      slice_ms = MIN2(slice_ms, DIV_ROUND_UP(left_ns, 1000000ull));
      VkResult result = nvkmd_pascal_chan_wait(wchan, wseq, (uint32_t)slice_ms);
      if (result == VK_ERROR_DEVICE_LOST)
         return vk_errorf(log_obj, result, "PascalGPU channel %u lost",
                          wchan->id);
   }
}

static VkResult
nvkmd_pascal_sync_wait_many(struct vk_device *device, uint32_t wait_count,
                            const struct vk_sync_wait *waits,
                            enum vk_sync_wait_flags wait_flags,
                            uint64_t abs_timeout_ns)
{
   return pascal_sync_wait(wait_count, waits, wait_flags, abs_timeout_ns,
                           device ? &device->base : NULL);
}

VkResult
nvkmd_pascal_sync_wait_for_gpu(struct nvkmd_pascal_chan *chan,
                               struct vk_object_base *log_obj,
                               uint32_t wait_count,
                               const struct vk_sync_wait *waits)
{
   for (uint32_t i = 0; i < wait_count; i++) {
      struct nvkmd_pascal_sync *s = vk_sync_as_nvkmd_pascal_sync(waits[i].sync);
      if (s == NULL) {
         return vk_errorf(log_obj, VK_ERROR_UNKNOWN,
                          "nvk/pascal: GPU wait on a foreign vk_sync type");
      }

      const uint64_t want = sync_is_binary(s) ? 1 : waits[i].wait_value;
      bool same_chan = false;
      bool found = false;
      struct nvkmd_pascal_chan *wchan = NULL;
      uint64_t wseq = 0;

      pthread_mutex_lock(&pascal_sync_mtx);
      sync_reap_locked(s, false);
      if (s->value >= want) {
         pthread_mutex_unlock(&pascal_sync_mtx);
         continue;
      }
      for (uint32_t p = 0; p < s->point_count; p++) {
         const struct nvkmd_pascal_sync_point *pt = &s->points[p];
         if (pt->value < want)
            continue;
         if (chan != NULL && pt->chan == chan) {
            /* Already submitted on our channel: the channel orders it */
            same_chan = true;
            break;
         }
         if (!found || (pt->chan == wchan && pt->seq < wseq)) {
            wchan = pt->chan;
            wseq = pt->seq;
            found = true;
         }
      }
      pthread_mutex_unlock(&pascal_sync_mtx);

      if (same_chan)
         continue;

      VkResult result;
      if (found) {
         result = nvkmd_pascal_chan_wait_forever(wchan, wseq, log_obj);
      } else {
         /* Signal not pending yet (CPU signal to come).  ASSISTED mode
          * should not get here, but block until it happens rather than
          * run ahead of the dependency.
          */
         const struct vk_sync_wait w = {
            .sync = waits[i].sync,
            .stage_mask = ~0,
            .wait_value = waits[i].wait_value,
         };
         result = pascal_sync_wait(1, &w, VK_SYNC_WAIT_COMPLETE, UINT64_MAX,
                                   log_obj);
      }
      if (result != VK_SUCCESS)
         return result;
   }

   return VK_SUCCESS;
}

struct vk_sync_type
nvkmd_pascal_sync_get_type(void)
{
   return (struct vk_sync_type) {
      .size = sizeof(struct nvkmd_pascal_sync),
      .features = VK_SYNC_FEATURE_BINARY |
                  VK_SYNC_FEATURE_TIMELINE |
                  VK_SYNC_FEATURE_GPU_WAIT |
                  VK_SYNC_FEATURE_GPU_MULTI_WAIT |
                  VK_SYNC_FEATURE_CPU_WAIT |
                  VK_SYNC_FEATURE_CPU_RESET |
                  VK_SYNC_FEATURE_CPU_SIGNAL |
                  VK_SYNC_FEATURE_WAIT_ANY |
                  VK_SYNC_FEATURE_WAIT_PENDING,
      .init = nvkmd_pascal_sync_init,
      .finish = nvkmd_pascal_sync_finish,
      .signal = nvkmd_pascal_sync_signal,
      .get_value = nvkmd_pascal_sync_get_value,
      .reset = nvkmd_pascal_sync_reset,
      .move = nvkmd_pascal_sync_move,
      .wait_many = nvkmd_pascal_sync_wait_many,
   };
}
