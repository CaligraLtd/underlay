// KosmicKrisp compute pipeline reuse. The Python harness owns the disk cache.
#include <vulkan/vulkan.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <vector>

#define CHECK(call) do { VkResult result = (call); if (result != VK_SUCCESS) { \
    std::fprintf(stderr, "%s returned %d\n", #call, result); std::exit(1); } } while (0)

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    unsigned count = std::atoi(argv[1]);
    if (count < 1 || count > 128) return 1;
    VkApplicationInfo app{VK_STRUCTURE_TYPE_APPLICATION_INFO};
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ci{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
    ci.pApplicationInfo = &app;
    VkInstance instance;
    CHECK(vkCreateInstance(&ci, nullptr, &instance));
    VkPhysicalDevice gpu;
    uint32_t num = 1;
    CHECK(vkEnumeratePhysicalDevices(instance, &num, &gpu));
    if (num != 1) return 1;

    float priority = 1;
    VkDeviceQueueCreateInfo qi{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
    qi.queueCount = 1;
    qi.pQueuePriorities = &priority;
    VkPhysicalDevicePipelineCreationCacheControlFeatures control{
        VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_CREATION_CACHE_CONTROL_FEATURES};
    control.pipelineCreationCacheControl = VK_TRUE;
    VkDeviceCreateInfo di{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
    di.pNext = &control;
    di.queueCreateInfoCount = 1;
    di.pQueueCreateInfos = &qi;
    VkDevice device;
    CHECK(vkCreateDevice(gpu, &di, nullptr, &device));

    std::ifstream input("cache.spv", std::ios::binary | std::ios::ate);
    auto bytes = input.tellg();
    if (bytes <= 0 || bytes % 4) return 1;
    std::vector<uint32_t> words(bytes / 4);
    input.seekg(0);
    if (!input.read(reinterpret_cast<char *>(words.data()), bytes)) return 1;
    VkShaderModuleCreateInfo sm{VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO};
    sm.codeSize = bytes;
    sm.pCode = words.data();
    VkShaderModule module;
    CHECK(vkCreateShaderModule(device, &sm, nullptr, &module));

    VkDescriptorSetLayoutBinding binding{0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT};
    VkDescriptorSetLayoutCreateInfo sl{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO};
    sl.bindingCount = 1;
    sl.pBindings = &binding;
    VkDescriptorSetLayout set;
    CHECK(vkCreateDescriptorSetLayout(device, &sl, nullptr, &set));
    VkPipelineLayoutCreateInfo li{VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    li.setLayoutCount = 1;
    li.pSetLayouts = &set;
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(device, &li, nullptr, &layout));

    uint32_t id = 0;
    VkSpecializationMapEntry entry{0, 0, sizeof(id)};
    VkSpecializationInfo spec{1, &entry, sizeof(id), &id};
    VkComputePipelineCreateInfo pc{VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO};
    pc.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    pc.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    pc.stage.module = module;
    pc.stage.pName = "main";
    pc.stage.pSpecializationInfo = &spec;
    pc.layout = layout;
    std::vector<VkPipeline> held(count);
    using Clock = std::chrono::steady_clock;
    auto create = [&](VkPipeline *out) {
        return vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &pc, nullptr, out);
    };
    auto start = Clock::now();
    for (id = 0; id < count; ++id) CHECK(create(&held[id]));
    auto end = Clock::now();
    // With no application cache, only a driver cache can satisfy this request.
    pc.flags = VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT;
    for (id = 0; id < count; ++id) {
        VkPipeline duplicate;
        CHECK(create(&duplicate));
        vkDestroyPipeline(device, duplicate, nullptr);
    }
    VkPipeline missing;
    if (create(&missing) != VK_PIPELINE_COMPILE_REQUIRED) return 1;
    std::printf("create_us=%lld\n", (long long)
        std::chrono::duration_cast<std::chrono::microseconds>(end - start).count());
    for (auto handle : held) vkDestroyPipeline(device, handle, nullptr);
    vkDestroyPipelineLayout(device, layout, nullptr);
    vkDestroyDescriptorSetLayout(device, set, nullptr);
    vkDestroyShaderModule(device, module, nullptr);
    vkDestroyDevice(device, nullptr);
    vkDestroyInstance(instance, nullptr);
}
