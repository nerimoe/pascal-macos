/*
 * vkrun: runs one compute SPIR-V module through NVK and dumps its storage buffer -- the bench for NAK
 * code-generation experiments (latency tables, control flow).
 *   vkrun <shader.spv> <groups_x> [words=4096] [print=16] [p0 p1 p2 p3]
 * Binding 0 is a zeroed HOST_VISIBLE storage buffer of <words> uint32; p0..p3 arrive as a 16-byte push
 * constant block (so loop counts cannot be constant-folded).  VKRUN_REPEAT=n runs the dispatch n times
 * and reports the fastest submission.  VK_KHR_shader_clock is enabled.  VKRUN_VRAM=1 puts the buffer in
 * DEVICE_LOCAL memory that is not mapped (bandwidth tests; nothing is printed but the time).
 *   cc -O2 -o vkrun vkrun.c -I$HOME/Vulkan-Headers/include -L$HOME/pascal-vk -lvulkan_nouveau \
 *      -Wl,-rpath,$HOME/pascal-vk
 */
#include <inttypes.h>
#include <time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan.h>

extern VKAPI_ATTR VkResult VKAPI_CALL
vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *pSupportedVersion);
extern VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL
vk_icdGetInstanceProcAddr(VkInstance instance, const char *pName);

#define CHECK(expr)                                                         \
   do {                                                                     \
      VkResult _r = (expr);                                                 \
      if (_r != VK_SUCCESS) {                                               \
         fprintf(stderr, "vkrun: %s failed: VkResult %d (line %d)\n",       \
                 #expr, (int)_r, __LINE__);                                 \
         exit(2);                                                           \
      }                                                                     \
   } while (0)

static void *
load_inst(VkInstance inst, const char *name)
{
   PFN_vkVoidFunction f = vk_icdGetInstanceProcAddr(inst, name);
   if (f == NULL) {
      fprintf(stderr, "vkrun: missing entrypoint %s\n", name);
      exit(2);
   }
   return (void *)f;
}

#define INST_FN(name) PFN_##name name = (PFN_##name)load_inst(inst, #name)
#define DEV_FN(name)                                                        \
   PFN_##name name = (PFN_##name)vkGetDeviceProcAddr(dev, #name);           \
   if (name == NULL) {                                                      \
      fprintf(stderr, "vkrun: missing device entrypoint %s\n", #name);      \
      exit(2);                                                              \
   }

static uint32_t *
read_file(const char *path, size_t *size)
{
   FILE *f = fopen(path, "rb");
   if (!f) {
      perror(path);
      exit(2);
   }
   fseek(f, 0, SEEK_END);
   long n = ftell(f);
   fseek(f, 0, SEEK_SET);
   uint32_t *p = malloc((size_t)n + 4);
   if (fread(p, 1, (size_t)n, f) != (size_t)n) {
      perror(path);
      exit(2);
   }
   fclose(f);
   *size = (size_t)n;
   return p;
}

int
main(int argc, char **argv)
{
   if (argc < 3) {
      fprintf(stderr, "usage: vkrun <shader.spv> <groups_x> [words] [print] [p0 p1 p2 p3]\n");
      return 2;
   }
   size_t spv_size;
   uint32_t *spv = read_file(argv[1], &spv_size);
   const uint32_t groups = (uint32_t)strtoul(argv[2], NULL, 0);
   const uint32_t words = argc > 3 ? (uint32_t)strtoul(argv[3], NULL, 0) : 4096;
   const uint32_t nprint = argc > 4 ? (uint32_t)strtoul(argv[4], NULL, 0) : 16;
   uint32_t push[4] = { 0, 0, 0, 0 };
   for (int i = 0; i < 4 && 5 + i < argc; i++)
      push[i] = (uint32_t)strtoul(argv[5 + i], NULL, 0);
   const char *rep_env = getenv("VKRUN_REPEAT");
   const int repeat = rep_env ? atoi(rep_env) : 1;

   uint32_t icd_version = 5;
   vk_icdNegotiateLoaderICDInterfaceVersion(&icd_version);

   VkInstance inst = VK_NULL_HANDLE;
   PFN_vkCreateInstance vkCreateInstance =
      (PFN_vkCreateInstance)load_inst(VK_NULL_HANDLE, "vkCreateInstance");
   const VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "vkrun",
      .apiVersion = VK_API_VERSION_1_2,
   };
   const VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
   };
   CHECK(vkCreateInstance(&ici, NULL, &inst));

   INST_FN(vkEnumeratePhysicalDevices);
   INST_FN(vkGetPhysicalDeviceQueueFamilyProperties);
   INST_FN(vkGetPhysicalDeviceMemoryProperties);
   INST_FN(vkCreateDevice);
   INST_FN(vkGetDeviceProcAddr);

   uint32_t pdev_count = 1;
   VkPhysicalDevice pdev;
   VkResult er = vkEnumeratePhysicalDevices(inst, &pdev_count, &pdev);
   if ((er != VK_SUCCESS && er != VK_INCOMPLETE) || pdev_count == 0) {
      fprintf(stderr, "vkrun: no Vulkan device\n");
      return 3;
   }

   uint32_t qf_count = 16;
   VkQueueFamilyProperties qfs[16];
   vkGetPhysicalDeviceQueueFamilyProperties(pdev, &qf_count, qfs);
   uint32_t qf = UINT32_MAX;
   for (uint32_t i = 0; i < qf_count; i++) {
      if (qfs[i].queueFlags & VK_QUEUE_COMPUTE_BIT) {
         qf = i;
         break;
      }
   }
   if (qf == UINT32_MAX) {
      fprintf(stderr, "vkrun: no compute queue family\n");
      return 2;
   }

   const float prio = 1.0f;
   const VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = qf,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   VkPhysicalDeviceShaderClockFeaturesKHR clockf = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_CLOCK_FEATURES_KHR,
      .shaderSubgroupClock = VK_TRUE,
      .shaderDeviceClock = VK_TRUE,
   };
   const char *exts[] = { VK_KHR_SHADER_CLOCK_EXTENSION_NAME };
   const VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .pNext = &clockf,
      .enabledExtensionCount = 1,
      .ppEnabledExtensionNames = exts,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
   };
   VkDevice dev = VK_NULL_HANDLE;
   CHECK(vkCreateDevice(pdev, &dci, NULL, &dev));

   DEV_FN(vkGetDeviceQueue);
   DEV_FN(vkCreateBuffer);
   DEV_FN(vkGetBufferMemoryRequirements);
   DEV_FN(vkAllocateMemory);
   DEV_FN(vkBindBufferMemory);
   DEV_FN(vkMapMemory);
   DEV_FN(vkCreateShaderModule);
   DEV_FN(vkCreateDescriptorSetLayout);
   DEV_FN(vkCreatePipelineLayout);
   DEV_FN(vkCreateComputePipelines);
   DEV_FN(vkCreateDescriptorPool);
   DEV_FN(vkAllocateDescriptorSets);
   DEV_FN(vkUpdateDescriptorSets);
   DEV_FN(vkCreateCommandPool);
   DEV_FN(vkAllocateCommandBuffers);
   DEV_FN(vkBeginCommandBuffer);
   DEV_FN(vkEndCommandBuffer);
   DEV_FN(vkCmdBindPipeline);
   DEV_FN(vkCmdBindDescriptorSets);
   DEV_FN(vkCmdPushConstants);
   DEV_FN(vkCmdDispatch);
   DEV_FN(vkCreateFence);
   DEV_FN(vkResetFences);
   DEV_FN(vkQueueSubmit);
   DEV_FN(vkWaitForFences);
   DEV_FN(vkDestroyDevice);

   VkQueue queue;
   vkGetDeviceQueue(dev, qf, 0, &queue);

   const VkDeviceSize buf_size = (VkDeviceSize)words * sizeof(uint32_t);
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
   const char *vram_env = getenv("VKRUN_VRAM");
   const int vram = vram_env && vram_env[0] == '1';
   uint32_t mt = UINT32_MAX;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
      const VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
      if (mt == UINT32_MAX && (req.memoryTypeBits & (1u << i)) &&
          (vram ? (f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) && !(f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)
                : (f & want) == want))
         mt = i;
   }
   if (mt == UINT32_MAX) {
      fprintf(stderr, "vkrun: no HOST_VISIBLE|HOST_COHERENT memory type\n");
      return 2;
   }
   const VkMemoryAllocateInfo mai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = req.size,
      .memoryTypeIndex = mt,
   };
   VkDeviceMemory mem;
   CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
   CHECK(vkBindBufferMemory(dev, buf, mem, 0));
   uint32_t *data = NULL;
   if (!vram)
      CHECK(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&data));

   const VkShaderModuleCreateInfo smci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = spv_size,
      .pCode = spv,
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
   const VkPushConstantRange pcr = {
      .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT,
      .offset = 0,
      .size = sizeof(push),
   };
   const VkPipelineLayoutCreateInfo plci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1,
      .pSetLayouts = &dsl,
      .pushConstantRangeCount = 1,
      .pPushConstantRanges = &pcr,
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

   const VkCommandPoolCreateInfo cpi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .queueFamilyIndex = qf,
   };
   VkCommandPool cpool;
   CHECK(vkCreateCommandPool(dev, &cpi, NULL, &cpool));
   const VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = cpool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
   };
   VkCommandBuffer cmd;
   CHECK(vkAllocateCommandBuffers(dev, &cbai, &cmd));
   const VkCommandBufferBeginInfo cbbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
   CHECK(vkBeginCommandBuffer(cmd, &cbbi));
   vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
   vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
   vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(push), push);
   vkCmdDispatch(cmd, groups, 1, 1);
   CHECK(vkEndCommandBuffer(cmd));

   const VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
   VkFence fence;
   CHECK(vkCreateFence(dev, &fci, NULL, &fence));
   const VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cmd,
   };
   double best = 1e30, total = 0;
   for (int r = 0; r < (repeat > 0 ? repeat : 1); r++) {
      if (data)
         memset(data, 0, buf_size);
      struct timespec t0, t1;
      clock_gettime(CLOCK_MONOTONIC, &t0);
      CHECK(vkQueueSubmit(queue, 1, &si, fence));
      VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, 60ull * 1000000000ull);
      clock_gettime(CLOCK_MONOTONIC, &t1);
      if (wr != VK_SUCCESS) {
         fprintf(stderr, "vkrun: vkWaitForFences: VkResult %d\n", (int)wr);
         return 2;
      }
      CHECK(vkResetFences(dev, 1, &fence));
      const double ns = (t1.tv_sec - t0.tv_sec) * 1e9 + (t1.tv_nsec - t0.tv_nsec);
      total += ns;
      if (ns < best)
         best = ns;
   }
   printf("time_ms %.3f (mean %.3f over %d)\n", best / 1e6, total / 1e6 / (repeat > 0 ? repeat : 1), repeat > 0 ? repeat : 1);
   for (uint32_t i = 0; data && i < nprint && i < words; i++)
      printf("w[%u] = %u (0x%08x)\n", i, data[i], data[i]);
   vkDestroyDevice(dev, NULL);
   return 0;
}
