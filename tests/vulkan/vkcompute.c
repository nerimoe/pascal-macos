/*
 * vkcompute: minimal Vulkan compute smoke test for NVK (nvkmd/pascal) on macOS.
 *
 *  - enumerates physical devices, prints vendor/device id, name, driver
 *  - creates a compute pipeline from embedded SPIR-V (below)
 *  - dispatches 1024 invocations (16 x 64) writing buf[gid] = gid*3+7 into a
 *    HOST_VISIBLE|HOST_COHERENT storage buffer, waits on a fence, checks all
 *
 * No Vulkan loader and no MoltenVK: it links directly against NVK's ICD
 * (libvulkan_nouveau.dylib) and bootstraps through vk_icdGetInstanceProcAddr.
 *
 * Build (guest):
 *   cc -O2 -Wall -o vkcompute vkcompute.c -I$HOME/Vulkan-Headers/include \
 *      -L$HOME/pascal-vk -lvulkan_nouveau -Wl,-rpath,$HOME/pascal-vk
 * Run:  ./vkcompute            (exit 0 = PASS, 1 = wrong results,
 *                               2 = Vulkan error, 3 = no device)
 *       ./vkcompute --list     (enumerate only)
 *       VKCOMPUTE_SYSMEM=1 ./vkcompute   (use a non-DEVICE_LOCAL memory type)
 *
 * Shader (vkcompute.comp), regenerate with
 *   glslangValidator -V --target-env vulkan1.0 --vn vkcompute_spv \
 *      -o vkcompute_spv.h vkcompute.comp
 *
 *   #version 450
 *   layout(local_size_x = 64) in;
 *   layout(std430, set = 0, binding = 0) buffer Buf { uint data[]; };
 *   void main()
 *   {
 *      uint gid = gl_GlobalInvocationID.x;
 *      data[gid] = gid * 3u + 7u;
 *   }
 *
 * SPDX-License-Identifier: MIT
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan.h>

/* glslangValidator 16.6.0 output for the shader above */
static const uint32_t vkcompute_spv[] = {
	0x07230203,0x00010000,0x0008000b,0x00000021,0x00000000,0x00020011,0x00000001,0x0006000b,
	0x00000001,0x4c534c47,0x6474732e,0x3035342e,0x00000000,0x0003000e,0x00000000,0x00000001,
	0x0006000f,0x00000005,0x00000004,0x6e69616d,0x00000000,0x0000000b,0x00060010,0x00000004,
	0x00000011,0x00000040,0x00000001,0x00000001,0x00030003,0x00000002,0x000001c2,0x00040005,
	0x00000004,0x6e69616d,0x00000000,0x00030005,0x00000008,0x00646967,0x00080005,0x0000000b,
	0x475f6c67,0x61626f6c,0x766e496c,0x7461636f,0x496e6f69,0x00000044,0x00030005,0x00000011,
	0x00667542,0x00050006,0x00000011,0x00000000,0x61746164,0x00000000,0x00030005,0x00000013,
	0x00000000,0x00040047,0x0000000b,0x0000000b,0x0000001c,0x00040047,0x00000010,0x00000006,
	0x00000004,0x00030047,0x00000011,0x00000003,0x00050048,0x00000011,0x00000000,0x00000023,
	0x00000000,0x00040047,0x00000013,0x00000021,0x00000000,0x00040047,0x00000013,0x00000022,
	0x00000000,0x00040047,0x00000020,0x0000000b,0x00000019,0x00020013,0x00000002,0x00030021,
	0x00000003,0x00000002,0x00040015,0x00000006,0x00000020,0x00000000,0x00040020,0x00000007,
	0x00000007,0x00000006,0x00040017,0x00000009,0x00000006,0x00000003,0x00040020,0x0000000a,
	0x00000001,0x00000009,0x0004003b,0x0000000a,0x0000000b,0x00000001,0x0004002b,0x00000006,
	0x0000000c,0x00000000,0x00040020,0x0000000d,0x00000001,0x00000006,0x0003001d,0x00000010,
	0x00000006,0x0003001e,0x00000011,0x00000010,0x00040020,0x00000012,0x00000002,0x00000011,
	0x0004003b,0x00000012,0x00000013,0x00000002,0x00040015,0x00000014,0x00000020,0x00000001,
	0x0004002b,0x00000014,0x00000015,0x00000000,0x0004002b,0x00000006,0x00000018,0x00000003,
	0x0004002b,0x00000006,0x0000001a,0x00000007,0x00040020,0x0000001c,0x00000002,0x00000006,
	0x0004002b,0x00000006,0x0000001e,0x00000040,0x0004002b,0x00000006,0x0000001f,0x00000001,
	0x0006002c,0x00000009,0x00000020,0x0000001e,0x0000001f,0x0000001f,0x00050036,0x00000002,
	0x00000004,0x00000000,0x00000003,0x000200f8,0x00000005,0x0004003b,0x00000007,0x00000008,
	0x00000007,0x00050041,0x0000000d,0x0000000e,0x0000000b,0x0000000c,0x0004003d,0x00000006,
	0x0000000f,0x0000000e,0x0003003e,0x00000008,0x0000000f,0x0004003d,0x00000006,0x00000016,
	0x00000008,0x0004003d,0x00000006,0x00000017,0x00000008,0x00050084,0x00000006,0x00000019,
	0x00000017,0x00000018,0x00050080,0x00000006,0x0000001b,0x00000019,0x0000001a,0x00060041,
	0x0000001c,0x0000001d,0x00000013,0x00000015,0x00000016,0x0003003e,0x0000001d,0x0000001b,
	0x000100fd,0x00010038
};

#define N_INVOCATIONS 1024u
#define LOCAL_SIZE 64u

/* Exported by every Mesa ICD (and by NVK's libvulkan_nouveau.dylib) */
extern VKAPI_ATTR VkResult VKAPI_CALL
vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *pSupportedVersion);
extern VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName);

#define CHECK(expr)                                                         \
   do {                                                                     \
      VkResult _r = (expr);                                                 \
      if (_r != VK_SUCCESS) {                                               \
         fprintf(stderr, "vkcompute: %s failed: VkResult %d (line %d)\n",   \
                 #expr, (int)_r, __LINE__);                                 \
         exit(2);                                                           \
      }                                                                     \
   } while (0)

static void *
load_inst(VkInstance inst, const char *name)
{
   PFN_vkVoidFunction f = vk_icdGetInstanceProcAddr(inst, name);
   if (f == NULL) {
      fprintf(stderr, "vkcompute: missing entrypoint %s\n", name);
      exit(2);
   }
   return (void *)f;
}

#define INST_FN(name) PFN_##name name = (PFN_##name)load_inst(inst, #name)
#define DEV_FN(name)                                                        \
   PFN_##name name = (PFN_##name)vkGetDeviceProcAddr(dev, #name);           \
   if (name == NULL) {                                                      \
      fprintf(stderr, "vkcompute: missing device entrypoint %s\n", #name);  \
      exit(2);                                                              \
   }

int
main(int argc, char **argv)
{
   const int list_only = argc > 1 && strcmp(argv[1], "--list") == 0;

   uint32_t icd_version = 5;
   VkResult nr = vk_icdNegotiateLoaderICDInterfaceVersion(&icd_version);
   printf("ICD interface version %u (negotiate %d)\n", icd_version, (int)nr);

   VkInstance inst = VK_NULL_HANDLE;
   PFN_vkCreateInstance vkCreateInstance =
      (PFN_vkCreateInstance)load_inst(VK_NULL_HANDLE, "vkCreateInstance");

   const VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "vkcompute",
      .applicationVersion = 1,
      .apiVersion = VK_API_VERSION_1_2,
   };
   const VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
   };
   CHECK(vkCreateInstance(&ici, NULL, &inst));

   INST_FN(vkDestroyInstance);
   INST_FN(vkEnumeratePhysicalDevices);
   INST_FN(vkGetPhysicalDeviceProperties2);
   INST_FN(vkGetPhysicalDeviceQueueFamilyProperties);
   INST_FN(vkGetPhysicalDeviceMemoryProperties);
   INST_FN(vkCreateDevice);
   INST_FN(vkGetDeviceProcAddr);

   uint32_t pdev_count = 0;
   CHECK(vkEnumeratePhysicalDevices(inst, &pdev_count, NULL));
   printf("%u physical device(s)\n", pdev_count);
   if (pdev_count == 0) {
      fprintf(stderr, "vkcompute: no Vulkan device (is PascalGPU.kext "
              "loaded? try PGPU_TRACE=1)\n");
      vkDestroyInstance(inst, NULL);
      return 3;
   }

   VkPhysicalDevice pdevs[8];
   if (pdev_count > 8)
      pdev_count = 8;
   VkResult er = vkEnumeratePhysicalDevices(inst, &pdev_count, pdevs);
   if (er != VK_SUCCESS && er != VK_INCOMPLETE)
      CHECK(er);

   for (uint32_t i = 0; i < pdev_count; i++) {
      VkPhysicalDeviceDriverProperties drv = {
         .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
      };
      VkPhysicalDeviceProperties2 p2 = {
         .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
         .pNext = &drv,
      };
      vkGetPhysicalDeviceProperties2(pdevs[i], &p2);
      const VkPhysicalDeviceProperties *p = &p2.properties;
      printf("[%u] vendor 0x%04x device 0x%04x \"%s\" type %d, API %u.%u.%u, "
             "driver \"%s\" (%s) 0x%08x\n", i, p->vendorID, p->deviceID,
             p->deviceName, (int)p->deviceType, VK_API_VERSION_MAJOR(p->apiVersion),
             VK_API_VERSION_MINOR(p->apiVersion), VK_API_VERSION_PATCH(p->apiVersion),
             drv.driverName, drv.driverInfo, p->driverVersion);
   }
   if (list_only) {
      vkDestroyInstance(inst, NULL);
      return 0;
   }

   VkPhysicalDevice pdev = pdevs[0];

   /* Queue family with compute */
   uint32_t qf_count = 0;
   vkGetPhysicalDeviceQueueFamilyProperties(pdev, &qf_count, NULL);
   VkQueueFamilyProperties qfs[16];
   if (qf_count > 16)
      qf_count = 16;
   vkGetPhysicalDeviceQueueFamilyProperties(pdev, &qf_count, qfs);
   uint32_t qf = UINT32_MAX;
   for (uint32_t i = 0; i < qf_count; i++) {
      if (qfs[i].queueFlags & VK_QUEUE_COMPUTE_BIT) {
         qf = i;
         break;
      }
   }
   if (qf == UINT32_MAX) {
      fprintf(stderr, "vkcompute: no compute queue family\n");
      return 2;
   }

   const float prio = 1.0f;
   const VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = qf,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   const VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
   };
   VkDevice dev = VK_NULL_HANDLE;
   CHECK(vkCreateDevice(pdev, &dci, NULL, &dev));

   DEV_FN(vkDestroyDevice);
   DEV_FN(vkGetDeviceQueue);
   DEV_FN(vkCreateBuffer);
   DEV_FN(vkDestroyBuffer);
   DEV_FN(vkGetBufferMemoryRequirements);
   DEV_FN(vkAllocateMemory);
   DEV_FN(vkFreeMemory);
   DEV_FN(vkBindBufferMemory);
   DEV_FN(vkMapMemory);
   DEV_FN(vkUnmapMemory);
   DEV_FN(vkCreateShaderModule);
   DEV_FN(vkDestroyShaderModule);
   DEV_FN(vkCreateDescriptorSetLayout);
   DEV_FN(vkDestroyDescriptorSetLayout);
   DEV_FN(vkCreatePipelineLayout);
   DEV_FN(vkDestroyPipelineLayout);
   DEV_FN(vkCreateComputePipelines);
   DEV_FN(vkDestroyPipeline);
   DEV_FN(vkCreateDescriptorPool);
   DEV_FN(vkDestroyDescriptorPool);
   DEV_FN(vkAllocateDescriptorSets);
   DEV_FN(vkUpdateDescriptorSets);
   DEV_FN(vkCreateCommandPool);
   DEV_FN(vkDestroyCommandPool);
   DEV_FN(vkAllocateCommandBuffers);
   DEV_FN(vkBeginCommandBuffer);
   DEV_FN(vkEndCommandBuffer);
   DEV_FN(vkCmdBindPipeline);
   DEV_FN(vkCmdBindDescriptorSets);
   DEV_FN(vkCmdDispatch);
   DEV_FN(vkCmdPipelineBarrier);
   DEV_FN(vkCreateFence);
   DEV_FN(vkDestroyFence);
   DEV_FN(vkQueueSubmit);
   DEV_FN(vkWaitForFences);

   VkQueue queue;
   vkGetDeviceQueue(dev, qf, 0, &queue);

   /* Storage buffer in HOST_VISIBLE | HOST_COHERENT memory */
   const VkDeviceSize buf_size = N_INVOCATIONS * sizeof(uint32_t);
   const VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = buf_size,
      .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
   };
   VkBuffer buf;
   CHECK(vkCreateBuffer(dev, &bci, NULL, &buf));

   VkMemoryRequirements req;
   vkGetBufferMemoryRequirements(dev, buf, &req);
   VkPhysicalDeviceMemoryProperties mp;
   vkGetPhysicalDeviceMemoryProperties(pdev, &mp);
   const VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                      VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
   /* VKCOMPUTE_SYSMEM=1: skip DEVICE_LOCAL|HOST_VISIBLE (BAR) types */
   const char *sysmem_env = getenv("VKCOMPUTE_SYSMEM");
   const int sysmem_only = sysmem_env && sysmem_env[0] == '1';
   uint32_t mt = UINT32_MAX;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
      printf("memory type %u: flags 0x%x heap %u\n", i,
             mp.memoryTypes[i].propertyFlags, mp.memoryTypes[i].heapIndex);
      if (sysmem_only && (mp.memoryTypes[i].propertyFlags &
                          VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT))
         continue;
      if (mt == UINT32_MAX && (req.memoryTypeBits & (1u << i)) &&
          (mp.memoryTypes[i].propertyFlags & want) == want)
         mt = i;
   }
   if (mt == UINT32_MAX) {
      fprintf(stderr, "vkcompute: no HOST_VISIBLE|HOST_COHERENT memory type\n");
      return 2;
   }
   printf("using memory type %u for %" PRIu64 " B\n", mt, (uint64_t)req.size);

   const VkMemoryAllocateInfo mai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = req.size,
      .memoryTypeIndex = mt,
   };
   VkDeviceMemory mem;
   CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
   CHECK(vkBindBufferMemory(dev, buf, mem, 0));

   uint32_t *data = NULL;
   CHECK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&data));
   for (uint32_t i = 0; i < N_INVOCATIONS; i++)
      data[i] = 0xdeadbeefu;

   /* Pipeline */
   const VkShaderModuleCreateInfo smci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = sizeof(vkcompute_spv),
      .pCode = vkcompute_spv,
   };
   VkShaderModule sm;
   CHECK(vkCreateShaderModule(dev, &smci, NULL, &sm));

   const VkDescriptorSetLayoutBinding binding = {
      .binding = 0,
      .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .descriptorCount = 1,
      .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
   };
   const VkDescriptorSetLayoutCreateInfo dslci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 1,
      .pBindings = &binding,
   };
   VkDescriptorSetLayout dsl;
   CHECK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));

   const VkPipelineLayoutCreateInfo plci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1,
      .pSetLayouts = &dsl,
   };
   VkPipelineLayout pl;
   CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &pl));

   const VkComputePipelineCreateInfo cpci = {
      .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
      .stage = {
         .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_COMPUTE_BIT,
         .module = sm,
         .pName = "main",
      },
      .layout = pl,
   };
   VkPipeline pipe;
   CHECK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cpci, NULL, &pipe));

   /* Descriptors */
   const VkDescriptorPoolSize ps = {
      .type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .descriptorCount = 1,
   };
   const VkDescriptorPoolCreateInfo dpci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
      .maxSets = 1,
      .poolSizeCount = 1,
      .pPoolSizes = &ps,
   };
   VkDescriptorPool dp;
   CHECK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
   const VkDescriptorSetAllocateInfo dsai = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = dp,
      .descriptorSetCount = 1,
      .pSetLayouts = &dsl,
   };
   VkDescriptorSet ds;
   CHECK(vkAllocateDescriptorSets(dev, &dsai, &ds));
   const VkDescriptorBufferInfo dbi = { .buffer = buf, .offset = 0, .range = buf_size };
   const VkWriteDescriptorSet wds = {
      .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
      .dstSet = ds,
      .dstBinding = 0,
      .descriptorCount = 1,
      .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .pBufferInfo = &dbi,
   };
   vkUpdateDescriptorSets(dev, 1, &wds, 0, NULL);

   /* Commands */
   const VkCommandPoolCreateInfo cpoolci = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .queueFamilyIndex = qf,
   };
   VkCommandPool cpool;
   CHECK(vkCreateCommandPool(dev, &cpoolci, NULL, &cpool));
   const VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = cpool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
   };
   VkCommandBuffer cmd;
   CHECK(vkAllocateCommandBuffers(dev, &cbai, &cmd));

   const VkCommandBufferBeginInfo cbbi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
   };
   CHECK(vkBeginCommandBuffer(cmd, &cbbi));
   vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
   vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
   vkCmdDispatch(cmd, N_INVOCATIONS / LOCAL_SIZE, 1, 1);
   const VkMemoryBarrier mb = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
      .srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT,
      .dstAccessMask = VK_ACCESS_HOST_READ_BIT,
   };
   vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                        VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
   CHECK(vkEndCommandBuffer(cmd));

   const VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
   VkFence fence;
   CHECK(vkCreateFence(dev, &fci, NULL, &fence));

   const VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cmd,
   };
   CHECK(vkQueueSubmit(queue, 1, &si, fence));
   VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, 10ull * 1000000000ull);
   if (wr != VK_SUCCESS) {
      fprintf(stderr, "vkcompute: vkWaitForFences: VkResult %d%s\n", (int)wr,
              wr == VK_TIMEOUT ? " (timeout after 10 s)" : "");
      return 2;
   }

   /* Check */
   uint32_t bad = 0;
   for (uint32_t i = 0; i < N_INVOCATIONS; i++) {
      const uint32_t expect = i * 3u + 7u;
      if (data[i] != expect) {
         if (bad < 8)
            fprintf(stderr, "  data[%u] = 0x%08x, expected 0x%08x\n", i,
                    data[i], expect);
         bad++;
      }
   }
   printf("data[0]=%u data[1]=%u data[1023]=%u; %u/%u wrong\n",
          data[0], data[1], data[N_INVOCATIONS - 1], bad, N_INVOCATIONS);

   vkUnmapMemory(dev, mem);
   vkDestroyFence(dev, fence, NULL);
   vkDestroyCommandPool(dev, cpool, NULL);
   vkDestroyDescriptorPool(dev, dp, NULL);
   vkDestroyPipeline(dev, pipe, NULL);
   vkDestroyPipelineLayout(dev, pl, NULL);
   vkDestroyDescriptorSetLayout(dev, dsl, NULL);
   vkDestroyShaderModule(dev, sm, NULL);
   vkDestroyBuffer(dev, buf, NULL);
   vkFreeMemory(dev, mem, NULL);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(inst, NULL);

   printf("RESULT %s\n", bad == 0 ? "PASS" : "FAIL");
   return bad == 0 ? 0 : 1;
}
