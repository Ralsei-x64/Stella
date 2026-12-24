// Probe the physical device, not just the loader. On Frame the loader can
// advertise KHR_display from another ICD while Venus exposes no HMD at all.
#include <stdbool.h>
#include <stdio.h>
#include <vulkan/vulkan.h>

static bool has_panel(VkPhysicalDevice device) {
    VkDisplayPropertiesKHR outputs[16];
    uint32_t count = 16;
    VkResult result = vkGetPhysicalDeviceDisplayPropertiesKHR(device, &count, outputs);
    if (result != VK_SUCCESS && result != VK_INCOMPLETE) return false;
    for (uint32_t i = 0; i < count; ++i) {
        VkDisplayModePropertiesKHR modes[32];
        uint32_t n = 32;
        result = vkGetDisplayModePropertiesKHR(device, outputs[i].display, &n, modes);
        if (result != VK_SUCCESS && result != VK_INCOMPLETE) continue;
        for (uint32_t j = 0; j < n; ++j) {
            VkDisplayModeParametersKHR p = modes[j].parameters;
            if (p.visibleRegion.width == 4000 && p.visibleRegion.height == 2040 &&
                p.refreshRate >= 89000 && p.refreshRate <= 121000) return true;
        }
    }
    return false;
}

int main(void) {
    const char *extensions[] = {VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_DISPLAY_EXTENSION_NAME,
                                VK_EXT_DIRECT_MODE_DISPLAY_EXTENSION_NAME};
    VkInstanceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .enabledExtensionCount = sizeof(extensions) / sizeof(*extensions),
        .ppEnabledExtensionNames = extensions,
    };
    VkInstance instance;
    VkResult result = vkCreateInstance(&info, NULL, &instance);
    if (result != VK_SUCCESS) {
        fprintf(stderr, "VR: direct display extensions unavailable (%d)\n", result);
        return 1;
    }
    bool found = false;
    VkPhysicalDevice devices[8];
    uint32_t count = 8;
    result = vkEnumeratePhysicalDevices(instance, &count, devices);
    if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
        for (uint32_t i = 0; i < count; ++i) {
            VkPhysicalDeviceProperties props;
            vkGetPhysicalDeviceProperties(devices[i], &props);
            if (props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) continue;
            if (has_panel(devices[i])) { found = true; break; }
        }
    }
    vkDestroyInstance(instance, NULL);
    if (!found) fprintf(stderr, "VR: no PS VR2 display mode on the Vulkan device\n");
    return found ? 0 : 1;
}
