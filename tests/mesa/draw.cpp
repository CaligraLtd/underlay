#include <vulkan/vulkan.h>

#include <array>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <thread>
#include <vector>

#define CHECK(call) do { VkResult result = (call); if (result != VK_SUCCESS) { \
    std::fprintf(stderr, "%s returned %d\n", #call, result); std::exit(1); } } while (0)

static VkDevice device;
static VkPhysicalDeviceMemoryProperties memory;

static VkDeviceMemory allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags) {
    for (unsigned i = 0; i < memory.memoryTypeCount; ++i) {
        if ((req.memoryTypeBits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & flags) == flags) {
            VkMemoryAllocateInfo info{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
            info.memoryTypeIndex = i;
            info.allocationSize = req.size;
            VkDeviceMemory mem;
            CHECK(vkAllocateMemory(device, &info, nullptr, &mem));
            return mem;
        }
    }
    std::fprintf(stderr, "No suitable memory type\n");
    std::exit(1);
}

// Exercise the private Venus → KosmicKrisp import path used by tiled Chromium.
static void explicitPitch() {
    VkSubresourceLayout plane{};
    VkImageDrmFormatModifierExplicitCreateInfoEXT modifier{
        VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT};
    modifier.drmFormatModifier = 0; // DRM_FORMAT_MOD_LINEAR
    modifier.drmFormatModifierPlaneCount = 1;
    modifier.pPlaneLayouts = &plane;
    VkImageCreateInfo ci{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    ci.pNext = &modifier;
    ci.imageType = VK_IMAGE_TYPE_2D;
    ci.format = VK_FORMAT_B8G8R8A8_UNORM;
    ci.extent = {740, 930, 1};
    ci.mipLevels = ci.arrayLayers = 1;
    ci.samples = VK_SAMPLE_COUNT_1_BIT;
    ci.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT;
    ci.usage = VK_IMAGE_USAGE_SAMPLED_BIT;

    VkImage image;
    for (unsigned pitch : {3072u, 3328u}) {
        plane.rowPitch = pitch;
        VkDeviceImageMemoryRequirements query{VK_STRUCTURE_TYPE_DEVICE_IMAGE_MEMORY_REQUIREMENTS};
        query.pCreateInfo = &ci;
        VkMemoryRequirements2 predicted{VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2};
        vkGetDeviceImageMemoryRequirements(device, &query, &predicted);
        CHECK(vkCreateImage(device, &ci, nullptr, &image));
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(device, image, &req);
        VkImageSubresource sub{VK_IMAGE_ASPECT_COLOR_BIT, 0, 0};
        VkSubresourceLayout actual;
        vkGetImageSubresourceLayout(device, image, &sub, &actual);
        if (actual.rowPitch != pitch || req.size < pitch * ci.extent.height ||
            req.size != predicted.memoryRequirements.size) {
            std::fprintf(stderr, "Incorrect imported image layout for pitch %u\n", pitch);
            std::exit(1);
        }
        vkDestroyImage(device, image, nullptr);
    }
    for (unsigned pitch : {0u, 2048u, 3071u, UINT32_MAX}) {
        plane.rowPitch = pitch;
        if (vkCreateImage(device, &ci, nullptr, &image) !=
            VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT) {
            std::fprintf(stderr, "Expected invalid layout error for pitch %u\n", pitch);
            std::exit(1);
        }
    }
}

static VkShaderModule shader(const char *file) {
    std::ifstream input(file, std::ios::binary | std::ios::ate);
    auto bytes = input.tellg();
    if (bytes <= 0 || bytes % 4) std::exit(1);
    std::vector<uint32_t> words(bytes / 4);
    input.seekg(0);
    if (!input.read(reinterpret_cast<char *>(words.data()), bytes)) std::exit(1);
    VkShaderModuleCreateInfo info{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
    info.codeSize = bytes;
    info.pCode = words.data();
    VkShaderModule module;
    CHECK(vkCreateShaderModule(device, &info, nullptr, &module));
    return module;
}

int main(int argc, char **argv) {
    bool failure = argc == 2 && !std::strcmp(argv[1], "fail");
    VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO};
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ci{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
    ci.pApplicationInfo = &app;
    VkInstance instance;
    CHECK(vkCreateInstance(&ci, nullptr, &instance));
    uint32_t count = 1;
    VkPhysicalDevice gpu;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    if (count != 1) return 1;
    vkGetPhysicalDeviceMemoryProperties(gpu, &memory);

    float priority = 1;
    VkDeviceQueueCreateInfo qi{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
    qi.queueCount = 1;
    qi.pQueuePriorities = &priority;
    VkPhysicalDeviceDynamicRenderingFeatures dyn{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES};
    dyn.dynamicRendering = true;
    VkDeviceCreateInfo di{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
    di.pNext = &dyn;
    di.queueCreateInfoCount = 1;
    di.pQueueCreateInfos = &qi;
    CHECK(vkCreateDevice(gpu, &di, nullptr, &device));
    explicitPitch();
    VkQueue queue;
    vkGetDeviceQueue(device, 0, 0, &queue);

    constexpr unsigned size = 32;
    VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
    VkImageCreateInfo imageInfo{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    imageInfo.imageType = VK_IMAGE_TYPE_2D;
    imageInfo.format = format;
    imageInfo.extent = {size, size, 1};
    imageInfo.mipLevels = imageInfo.arrayLayers = 1;
    imageInfo.samples = VK_SAMPLE_COUNT_1_BIT;
    imageInfo.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    VkImage image;
    CHECK(vkCreateImage(device, &imageInfo, nullptr, &image));
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(device, image, &req);
    auto backing = allocate(req, 0);
    CHECK(vkBindImageMemory(device, image, backing, 0));
    VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    vi.image = image;
    vi.format = format;
    vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
    vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkImageView view;
    CHECK(vkCreateImageView(device, &vi, nullptr, &view));

    VkBufferCreateInfo bi{VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO};
    bi.size = size * size * 4;
    bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    VkBuffer readback;
    CHECK(vkCreateBuffer(device, &bi, nullptr, &readback));
    vkGetBufferMemoryRequirements(device, readback, &req);
    auto host = allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    CHECK(vkBindBufferMemory(device, readback, host, 0));

    VkPipelineShaderStageCreateInfo stages[2]{};
    for (unsigned i = 0; i < 2; ++i) {
        stages[i].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stages[i].stage = i ? VK_SHADER_STAGE_FRAGMENT_BIT : VK_SHADER_STAGE_VERTEX_BIT;
        stages[i].module = shader(i ? "frag.spv" : "vert.spv");
        stages[i].pName = "main";
    }
    VkPipelineLayoutCreateInfo li{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(device, &li, nullptr, &layout));
    VkPipelineRenderingCreateInfo ri{VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO};
    ri.colorAttachmentCount = 1;
    ri.pColorAttachmentFormats = &format;
    VkPipelineVertexInputStateCreateInfo vertex{VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ia{VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO};
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    VkRect2D rect{{0, 0}, {size, size}};
    VkViewport viewport{0, 0, size, size, 0, 1};
    VkPipelineViewportStateCreateInfo vp{VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO};
    vp.viewportCount = vp.scissorCount = 1;
    vp.pViewports = &viewport;
    vp.pScissors = &rect;
    VkPipelineRasterizationStateCreateInfo rs{VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
    rs.lineWidth = 1;
    VkPipelineMultisampleStateCreateInfo ms{VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO};
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState color{};
    color.colorWriteMask = 15;
    VkPipelineColorBlendStateCreateInfo blend{VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO};
    blend.attachmentCount = 1;
    blend.pAttachments = &color;
    VkGraphicsPipelineCreateInfo gi{VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO};
    gi.pNext = &ri;
    gi.stageCount = 2;
    gi.pStages = stages;
    gi.pVertexInputState = &vertex;
    gi.pInputAssemblyState = &ia;
    gi.pViewportState = &vp;
    gi.pRasterizationState = &rs;
    gi.pMultisampleState = &ms;
    gi.pColorBlendState = &blend;
    gi.layout = layout;
    VkPipeline pipeline;
    CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &gi, nullptr, &pipeline));

    constexpr unsigned workers = 8;
    std::array<VkCommandPool, workers> pools;
    std::array<VkCommandBuffer, workers> buffers;
    std::array<std::thread, workers> threads;
    std::atomic<unsigned> arrived{0};
    for (unsigned i = 0; i < workers; ++i) {
        threads[i] = std::thread([&, i] {
            VkCommandPoolCreateInfo pool{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
            CHECK(vkCreateCommandPool(device, &pool, nullptr, &pools[i]));
            VkCommandBufferAllocateInfo ai{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
            ai.commandPool = pools[i];
            ai.commandBufferCount = 1;
            CHECK(vkAllocateCommandBuffers(device, &ai, &buffers[i]));
            auto cmd = buffers[i];
            VkCommandBufferBeginInfo begin{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
            CHECK(vkBeginCommandBuffer(cmd, &begin));
            VkImageMemoryBarrier barrier{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
            barrier.image = image;
            barrier.subresourceRange = vi.subresourceRange;
            barrier.newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
            barrier.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                                 0, 0, nullptr, 0, nullptr, 1, &barrier);
            VkRenderingAttachmentInfo target{VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO};
            target.imageView = view;
            target.imageLayout = barrier.newLayout;
            target.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
            target.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
            VkRenderingInfo rendering{VK_STRUCTURE_TYPE_RENDERING_INFO};
            rendering.renderArea = rect;
            rendering.layerCount = rendering.colorAttachmentCount = 1;
            rendering.pColorAttachments = &target;
            vkCmdBeginRendering(cmd, &rendering);
            vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
            ++arrived;
            while (arrived.load() != workers) std::this_thread::yield();
            vkCmdDraw(cmd, 3, 1, 0, 0);
            vkCmdDraw(cmd, 3, 1, 0, 0);
            vkCmdEndRendering(cmd);
            barrier.oldLayout = barrier.newLayout;
            barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
            barrier.srcAccessMask = barrier.dstAccessMask;
            barrier.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 0, 0, nullptr, 0, nullptr, 1, &barrier);
            VkBufferImageCopy copy{};
            copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            copy.imageExtent = imageInfo.extent;
            vkCmdCopyImageToBuffer(cmd, image, barrier.newLayout, readback, 1, &copy);
            VkMemoryBarrier ready{VK_STRUCTURE_TYPE_MEMORY_BARRIER};
            ready.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            ready.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
            vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                                 0, 1, &ready, 0, nullptr, 0, nullptr);
            auto result = vkEndCommandBuffer(cmd);
            if (result != (failure ? VK_ERROR_UNKNOWN : VK_SUCCESS)) {
                std::fprintf(stderr, "vkEndCommandBuffer returned %d\n", result);
                std::exit(1);
            }
        });
    }
    for (auto &t : threads) t.join();
    if (!failure) {
        VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO};
        submit.commandBufferCount = 1;
        submit.pCommandBuffers = buffers.data();
        CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
        CHECK(vkQueueWaitIdle(queue));
        void *pixels;
        CHECK(vkMapMemory(device, host, 0, bi.size, 0, &pixels));
        for (unsigned i = 0; i < size * size; ++i) {
            if (static_cast<uint32_t *>(pixels)[i] != 0xff00ff00u) {
                std::fprintf(stderr, "pixel %u is %08x\n", i, static_cast<uint32_t *>(pixels)[i]);
                return 1;
            }
        }
        vkUnmapMemory(device, host);
    }
    for (auto pool : pools) vkDestroyCommandPool(device, pool, nullptr);
    vkDestroyPipeline(device, pipeline, nullptr);
    vkDestroyPipelineLayout(device, layout, nullptr);
    for (auto &stage : stages) vkDestroyShaderModule(device, stage.module, nullptr);
    vkDestroyBuffer(device, readback, nullptr);
    vkFreeMemory(device, host, nullptr);
    vkDestroyImageView(device, view, nullptr);
    vkDestroyImage(device, image, nullptr);
    vkFreeMemory(device, backing, nullptr);
    vkDestroyDevice(device, nullptr);
    vkDestroyInstance(instance, nullptr);
    std::puts(failure ? "8 failed recordings rejected" : "8 recordings, 1024 pixels verified");
}
