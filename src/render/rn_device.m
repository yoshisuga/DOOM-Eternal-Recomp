// Device bring-up (the engine's renderSystem init, F_141cc350e / F_141cc38fa / F_141cc80e0 / F_141d099ae): the engine
// asks what the GPU can do, then creates its instance, device, queues and window surface. Here the answers come from
// the Metal device and what this renderer implements, and the objects the engine gets back are tokens for the
// renderer's own state (rn_gpu: the MTLDevice and its command queues; RnSurface: the window's CAMetalLayer).
//
// The engine's own requirements (its fatal errors): Vulkan 1.1; the extensions it lists at 0x142eae6d8 that are not
// vendor or ray-tracing ones; 16- and 8-bit storage buffer access; its subgroup operations and stages;
// minStorageBufferOffsetAlignment <= 16.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "rn_mtl.h"
#include "rn.h"

int rn_trace;
RnGpu rn_gpu;
static pthread_once_t gpu_once = PTHREAD_ONCE_INIT;
static void gpu_init(void) {
    rn_trace = getenv("RT_RN_TRACE") != NULL;
    id<MTLDevice> d = MTLCreateSystemDefaultDevice();
    if (!d) { RN_LOG("no Metal device\n"); return; }
    rn_gpu.mtl = RN_RETAIN(d);
    snprintf(rn_gpu.name, sizeof rn_gpu.name, "%s", d.name.UTF8String);
    rn_gpu.working_set = d.recommendedMaxWorkingSetSize;
#if TARGET_OS_IPHONE
    // Unified memory: the game sizes its texture pool and buffers from this heap, and GPU memory counts against the app's
    // limit (about 6 GB), so the game sees a smaller heap. RT_VRAM_MB overrides (default 1536).
    { const char *e = getenv("RT_VRAM_MB"); uint64_t cap = (uint64_t)(e && atoi(e) > 0 ? atoi(e) : 1536) << 20;
      if (rn_gpu.working_set > cap) { RN_LOG("iOS: GPU heap reported to the game capped at %llu MB (RT_VRAM_MB)\n", (unsigned long long)(cap >> 20)); rn_gpu.working_set = cap; } }
#endif
    rn_m4 = [d supportsFamily:MTLGPUFamilyMetal4] && !getenv("RT_RN_METAL3");   // decided here: the device's names show it
    RN_LOG("Metal device %s, working set %.1f GiB, BC %d; ray tracing %s, sampler LOD bias %s\n", rn_gpu.name, rn_gpu.working_set / 1073741824.0,
           d.supportsBCTextureCompression, rn_rt_enabled() ? "offered" : "not offered (needs an M3 or later)", rn_lod_bias() ? "on" : "off (needs an M5 or later and macOS 26)");
}
void rn_gpu_init(void) { pthread_once(&gpu_once, gpu_init); }
#define N(a) (sizeof(a) / sizeof *(a))

// ---------------- proc addresses ----------------
// The engine's loaders (F_141cc64c0 for device commands) store the result in their function-pointer globals and give
// up on a null one: each command's entry is its native, or its trap (rn_trap.c).
void I_vulkan_1_dll_vkGetDeviceProcAddr(CPU *c) { RET(A1 ? rn_entry(PTR(A1)) : 0); }
void I_vulkan_1_dll_vkGetInstanceProcAddr(CPU *c) { RET(A1 ? rn_entry(PTR(A1)) : 0); }

// ---------------- extensions ----------------
static const char *const inst_exts[] = {
    "VK_KHR_surface", "VK_KHR_win32_surface", "VK_KHR_get_surface_capabilities2", "VK_KHR_get_physical_device_properties2",
    "VK_EXT_swapchain_colorspace",   // HDR10 (rn_frame.m): the engine wants it before it offers HDR
};
// The engine's list minus what the renderer does not provide: AMD shader extensions and NVX (vendor paths),
// ray tracing / acceleration structures / deferred host operations / buffer device address (a later milestone on Metal
// ray tracing), sampler min/max filtering (no Metal equivalent), mesh shaders, full-screen exclusive, HDR metadata.
static const char *const dev_exts[] = {
    "VK_KHR_swapchain", "VK_KHR_8bit_storage", "VK_KHR_16bit_storage", "VK_KHR_shader_float16_int8",
    "VK_EXT_descriptor_indexing", "VK_EXT_shader_subgroup_ballot", "VK_KHR_spirv_1_4", "VK_KHR_shader_float_controls",
    "VK_KHR_push_descriptor", "VK_KHR_dedicated_allocation", "VK_KHR_driver_properties", "VK_EXT_memory_priority",
    "VK_EXT_hdr_metadata",   // vkSetHdrMetadataEXT below: the layer's EDR metadata
};
// the standard two-call enumeration into the engine's VkExtensionProperties array
static uint32_t enum_exts(const char *const *l, uint32_t n, uint64_t pcount, uint64_t out) {
    uint32_t *count = PTR(pcount);
    if (!out) { *count = n; return VK_SUCCESS; }
    uint32_t k = *count < n ? *count : n;
    VkExtensionProperties *p = PTR(out);
    for (uint32_t i = 0; i < k; i++) { memset(&p[i], 0, sizeof *p); snprintf(p[i].extensionName, sizeof p[i].extensionName, "%s", l[i]); p[i].specVersion = 1; }
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}
// vkEnumerateInstanceExtensionProperties(layerName, count, props)
void I_vulkan_1_dll_vkEnumerateInstanceExtensionProperties(CPU *c) { RET(A0 ? VK_ERROR_LAYER_NOT_PRESENT : enum_exts(inst_exts, N(inst_exts), A1, A2)); }
// vkEnumerateDeviceExtensionProperties(physicalDevice, layerName, count, props)
// Ray tracing (RT_RN_RT=1 while it is being built, src/render/rn_rt.m): the engine's RT path wants these seven
// (141cc30e8: all found) and the matching features before it sets its RT-supported flag (0x14667ec50).
static const char *const rt_exts[] = {
    "VK_KHR_acceleration_structure", "VK_KHR_ray_tracing_pipeline", "VK_KHR_deferred_host_operations",
    "VK_KHR_buffer_device_address", "VK_KHR_pipeline_library", "VK_EXT_descriptor_indexing", "VK_KHR_spirv_1_4", "VK_KHR_shader_float_controls",
};
// The GPU is of Apple family n or later (7: M1, 8: M2, 9: M3 and M4, 10: M5). RT_RN_FAMILY=n makes it answer as a
// family n GPU would, to try the older chips' paths on a newer one.
bool rn_family(int n) {
    static int fam;
    if (!fam) {
        const char *e = getenv("RT_RN_FAMILY");
        if (e && atoi(e) > 0) fam = atoi(e);
        else {
            id<MTLDevice> d = rn_gpu.mtl ? RN_OBJ(id<MTLDevice>, rn_gpu.mtl) : MTLCreateSystemDefaultDevice();
            for (fam = 1; fam < 32 && [d supportsFamily:(MTLGPUFamily)(1001 + fam)]; fam++) {}
        }
    }
    return fam >= n;
}
bool rn_lod_bias(void) { if (@available(macOS 26.0, *)) return rn_family(10); return false; }
// Ray tracing is offered to the engine from the M3 on (Apple9), unless RT_RN_NO_RT: the build inputs are the engine's
// row-major transforms and, on Metal 4, buffer addresses, which the M1 and M2 do not take (Metal Feature Set Tables).
// Without it the engine's own "ray tracing supported" flag stays off and its menu does not offer it.
bool rn_rt_enabled(void) { static int on = -1; if (on < 0) on = getenv("RT_RN_NO_RT") == NULL && rn_family(9); return on; }
void I_vulkan_1_dll_vkEnumerateDeviceExtensionProperties(CPU *c) {
    if (A1) { RET(VK_ERROR_LAYER_NOT_PRESENT); return; }
    static const char *all[64]; static uint32_t n;
    if (!n) {
        for (uint32_t i = 0; i < N(dev_exts); i++) all[n++] = dev_exts[i];
        if (rn_rt_enabled()) for (uint32_t i = 0; i < N(rt_exts); i++) {
            bool dup = false; for (uint32_t k = 0; k < n; k++) dup |= !strcmp(all[k], rt_exts[i]);
            if (!dup) all[n++] = rt_exts[i];
        }
    }
    RET(enum_exts(all, n, A2, A3));
}

// ---------------- instance and physical device ----------------
// vkCreateInstance(createInfo, alloc, *instance): the token is rn_gpu (one GPU, one instance)
void I_vulkan_1_dll_vkCreateInstance(CPU *c) {
    rn_gpu_init();
    const VkInstanceCreateInfo *ci = PTR(A0);
    if (!rn_gpu.mtl) { RET(VK_ERROR_INITIALIZATION_FAILED); return; }
    const VkApplicationInfo *ai = ci->pApplicationInfo;
    RN_LOG("vkCreateInstance: '%s' / '%s', API %u.%u, %u layers, %u extensions\n",
           ai && ai->pApplicationName ? ai->pApplicationName : "", ai && ai->pEngineName ? ai->pEngineName : "",
           ai ? VK_API_VERSION_MAJOR(ai->apiVersion) : 1, ai ? VK_API_VERSION_MINOR(ai->apiVersion) : 0,
           ci->enabledLayerCount, ci->enabledExtensionCount);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) RN_TRACE("  instance extension %s\n", ci->ppEnabledExtensionNames[i]);
    *(uint64_t *)PTR(A2) = RN_TOKEN(&rn_gpu);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyInstance(CPU *c) { }
// vkEnumeratePhysicalDevices(instance, count, devices)
void I_vulkan_1_dll_vkEnumeratePhysicalDevices(CPU *c) {
    uint32_t *count = PTR(A1);
    if (!A2) { *count = 1; RET(VK_SUCCESS); return; }
    if (!*count) { RET(VK_INCOMPLETE); return; }
    *(uint64_t *)PTR(A2) = RN_TOKEN(&rn_gpu); *count = 1;
    RET(VK_SUCCESS);
}

// Apple's GPU driver: the AGX bundle Metal loaded for this GPU (AGXMetalG17X.bundle etc.), version "362.5.1"
static const char *agx_name(void) {
    static char name[64]; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *b = [NSBundle bundleForClass:[RN_OBJ(id<MTLDevice>, rn_gpu.mtl) class]];
        NSString *v = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        snprintf(name, sizeof name, "AGX %s", v.length ? v.UTF8String : "?");
    });
    return name;
}
static uint32_t agx_version(void) {
    unsigned a = 0, b = 0, c = 0; sscanf(agx_name(), "AGX %u.%u.%u", &a, &b, &c);
    return VK_MAKE_VERSION(a, b, c);
}

static void fill_props(VkPhysicalDeviceProperties *p) {
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    memset(p, 0, sizeof *p);
    p->apiVersion = VK_API_VERSION_1_2;
    p->driverVersion = agx_version();
    p->vendorID = 0x106B;   // Apple
    p->deviceID = 1;
    p->deviceType = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    snprintf(p->deviceName, sizeof p->deviceName, "%s", rn_gpu.name);
    memcpy(p->pipelineCacheUUID, "rn-metal-0000001", 16);
    VkPhysicalDeviceLimits *l = &p->limits;
    l->maxImageDimension1D = l->maxImageDimension2D = l->maxImageDimensionCube = 16384;
    l->maxImageDimension3D = 2048;
    l->maxImageArrayLayers = 2048;
    l->maxTexelBufferElements = 1u << 26;
    l->maxUniformBufferRange = 65536;
    l->maxStorageBufferRange = 1u << 30;
    l->maxPushConstantsSize = 256;
    l->maxMemoryAllocationCount = l->maxSamplerAllocationCount = 1u << 20;
    l->bufferImageGranularity = 1;
    l->sparseAddressSpaceSize = 1ull << 40;
    l->maxBoundDescriptorSets = 8;
    l->maxPerStageDescriptorSamplers = 1024;
    l->maxPerStageDescriptorUniformBuffers = l->maxPerStageDescriptorStorageBuffers = l->maxPerStageDescriptorStorageImages = 64;
    l->maxPerStageDescriptorSampledImages = 1u << 20;   // argument buffers (tier 2): id Tech 7's bindless texture table
    l->maxPerStageDescriptorInputAttachments = 8;
    l->maxPerStageResources = 1u << 20;
    l->maxDescriptorSetSamplers = 1024;
    l->maxDescriptorSetUniformBuffers = l->maxDescriptorSetStorageBuffers = l->maxDescriptorSetStorageImages = 128;
    l->maxDescriptorSetUniformBuffersDynamic = l->maxDescriptorSetStorageBuffersDynamic = 16;
    l->maxDescriptorSetSampledImages = 1u << 20;
    l->maxDescriptorSetInputAttachments = 8;
    l->maxVertexInputAttributes = l->maxVertexInputBindings = 31;
    l->maxVertexInputAttributeOffset = 2047; l->maxVertexInputBindingStride = 2048;
    l->maxVertexOutputComponents = l->maxFragmentInputComponents = 124;
    l->maxFragmentOutputAttachments = l->maxColorAttachments = 8;
    l->maxFragmentDualSrcAttachments = 1;
    l->maxFragmentCombinedOutputResources = 64;
    l->maxComputeSharedMemorySize = (uint32_t)d.maxThreadgroupMemoryLength;
    l->maxComputeWorkGroupCount[0] = l->maxComputeWorkGroupCount[1] = l->maxComputeWorkGroupCount[2] = 65535;
    l->maxComputeWorkGroupInvocations = 1024;
    l->maxComputeWorkGroupSize[0] = l->maxComputeWorkGroupSize[1] = 1024; l->maxComputeWorkGroupSize[2] = 64;
    l->subPixelPrecisionBits = l->subTexelPrecisionBits = l->mipmapPrecisionBits = 8;
    l->maxDrawIndexedIndexValue = UINT32_MAX;
    l->maxDrawIndirectCount = 1u << 30;
    l->maxSamplerLodBias = 16; l->maxSamplerAnisotropy = 16;
    l->maxViewports = 16;
    l->maxViewportDimensions[0] = l->maxViewportDimensions[1] = 16384;
    l->viewportBoundsRange[0] = -32768; l->viewportBoundsRange[1] = 32767;
    l->viewportSubPixelBits = 8;
    l->minMemoryMapAlignment = 64;
    l->minTexelBufferOffsetAlignment = l->minUniformBufferOffsetAlignment = l->minStorageBufferOffsetAlignment = 16;
    l->minTexelOffset = l->minTexelGatherOffset = -8; l->maxTexelOffset = l->maxTexelGatherOffset = 7;
    l->minInterpolationOffset = -0.5f; l->maxInterpolationOffset = 0.4375f; l->subPixelInterpolationOffsetBits = 4;
    l->maxFramebufferWidth = l->maxFramebufferHeight = 16384; l->maxFramebufferLayers = 2048;
    l->framebufferColorSampleCounts = l->framebufferDepthSampleCounts = l->framebufferStencilSampleCounts =
    l->framebufferNoAttachmentsSampleCounts = l->sampledImageColorSampleCounts = l->sampledImageIntegerSampleCounts =
    l->sampledImageDepthSampleCounts = l->sampledImageStencilSampleCounts = l->storageImageSampleCounts =
        VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_2_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->maxSampleMaskWords = 1;
    l->timestampComputeAndGraphics = VK_TRUE;
    l->timestampPeriod = 1.0f;   // the renderer writes GPU timestamps in nanoseconds
    l->maxClipDistances = l->maxCombinedClipAndCullDistances = 8;
    l->discreteQueuePriorities = 2;
    l->pointSizeRange[0] = 1; l->pointSizeRange[1] = 511; l->pointSizeGranularity = 1;
    l->lineWidthRange[0] = l->lineWidthRange[1] = 1;
    l->standardSampleLocations = VK_TRUE;
    l->optimalBufferCopyOffsetAlignment = l->optimalBufferCopyRowPitchAlignment = 16;
    l->nonCoherentAtomSize = 64;
}
// vkGetPhysicalDeviceProperties(physicalDevice, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceProperties(CPU *c) { fill_props(PTR(A1)); }

typedef struct { VkStructureType sType; void *pNext; } Chain;
static void fill_props_chain(void *next) {
    for (Chain *s = next; s; s = s->pNext) switch (s->sType) {
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_TRACING_PIPELINE_PROPERTIES_KHR: {
        VkPhysicalDeviceRayTracingPipelinePropertiesKHR *p = (void *)s;
        p->shaderGroupHandleSize = 32; p->maxRayRecursionDepth = 1; p->maxShaderGroupStride = 4096;
        p->shaderGroupBaseAlignment = 64; p->shaderGroupHandleCaptureReplaySize = 32; p->maxRayDispatchInvocationCount = 1u << 30;
        p->shaderGroupHandleAlignment = 32; p->maxRayHitAttributeSize = 32;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_PROPERTIES_KHR: {
        VkPhysicalDeviceAccelerationStructurePropertiesKHR *p = (void *)s;
        p->maxGeometryCount = 1u << 24; p->maxInstanceCount = 1u << 24; p->maxPrimitiveCount = 1u << 29;
        p->maxPerStageDescriptorAccelerationStructures = p->maxPerStageDescriptorUpdateAfterBindAccelerationStructures = 16;
        p->maxDescriptorSetAccelerationStructures = p->maxDescriptorSetUpdateAfterBindAccelerationStructures = 16;
        p->minAccelerationStructureScratchOffsetAlignment = 256;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES: {
        VkPhysicalDeviceDriverProperties *p = (void *)s;
        p->driverID = VK_DRIVER_ID_MOLTENVK;   // nearest registered ID for "on Metal"; nothing vendor-specific follows from it
        snprintf(p->driverName, sizeof p->driverName, "Apple");           // the performance overlay: the line under the API
        snprintf(p->driverInfo, sizeof p->driverInfo, "%s", agx_name());  // and "Driver %s"
        p->conformanceVersion = (VkConformanceVersion){1, 2, 0, 0};
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES: {
        VkPhysicalDeviceSubgroupProperties *p = (void *)s;
        p->subgroupSize = 32;   // Apple GPUs: 32-wide SIMD groups (MSL simd_* functions)
        p->supportedStages = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_COMPUTE_BIT;
        p->supportedOperations = VK_SUBGROUP_FEATURE_BASIC_BIT | VK_SUBGROUP_FEATURE_VOTE_BIT | VK_SUBGROUP_FEATURE_BALLOT_BIT |
                                 VK_SUBGROUP_FEATURE_ARITHMETIC_BIT | VK_SUBGROUP_FEATURE_SHUFFLE_BIT |
                                 VK_SUBGROUP_FEATURE_SHUFFLE_RELATIVE_BIT | VK_SUBGROUP_FEATURE_QUAD_BIT;
        p->quadOperationsInAllStages = VK_FALSE;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_PROPERTIES: {
        VkPhysicalDeviceDescriptorIndexingProperties *p = (void *)s;
        uint32_t big = 1u << 20;
        p->maxUpdateAfterBindDescriptorsInAllPools = big;
        p->shaderSampledImageArrayNonUniformIndexingNative = p->shaderStorageBufferArrayNonUniformIndexingNative = VK_TRUE;
        p->maxPerStageDescriptorUpdateAfterBindSamplers = 1024;
        p->maxPerStageDescriptorUpdateAfterBindUniformBuffers = p->maxPerStageDescriptorUpdateAfterBindStorageBuffers = 64;
        p->maxPerStageDescriptorUpdateAfterBindSampledImages = big;
        p->maxPerStageDescriptorUpdateAfterBindStorageImages = 64;
        p->maxPerStageDescriptorUpdateAfterBindInputAttachments = 8;
        p->maxPerStageUpdateAfterBindResources = big;
        p->maxDescriptorSetUpdateAfterBindSamplers = 1024;
        p->maxDescriptorSetUpdateAfterBindUniformBuffers = p->maxDescriptorSetUpdateAfterBindStorageBuffers = 128;
        p->maxDescriptorSetUpdateAfterBindUniformBuffersDynamic = p->maxDescriptorSetUpdateAfterBindStorageBuffersDynamic = 16;
        p->maxDescriptorSetUpdateAfterBindSampledImages = big;
        p->maxDescriptorSetUpdateAfterBindStorageImages = 128;
        p->maxDescriptorSetUpdateAfterBindInputAttachments = 8;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PUSH_DESCRIPTOR_PROPERTIES_KHR:
        ((VkPhysicalDevicePushDescriptorPropertiesKHR *)s)->maxPushDescriptors = 32; break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FLOAT_CONTROLS_PROPERTIES: {
        VkPhysicalDeviceFloatControlsProperties *p = (void *)s;
        p->denormBehaviorIndependence = p->roundingModeIndependence = VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_ALL;
        p->shaderSignedZeroInfNanPreserveFloat16 = p->shaderSignedZeroInfNanPreserveFloat32 = VK_TRUE;
        p->shaderRoundingModeRTEFloat16 = p->shaderRoundingModeRTEFloat32 = VK_TRUE;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES:
        ((VkPhysicalDeviceMaintenance3Properties *)s)->maxPerSetDescriptors = 1u << 20;
        ((VkPhysicalDeviceMaintenance3Properties *)s)->maxMemoryAllocationSize = rn_gpu.working_set;
        break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES:
        memcpy(((VkPhysicalDeviceIDProperties *)s)->deviceUUID, "rn-apple-gpu-001", 16);
        memcpy(((VkPhysicalDeviceIDProperties *)s)->driverUUID, "rn-metal-driver1", 16);
        break;
    default: RN_LOG("properties2: struct type %d left as the engine gave it\n", s->sType); break;
    }
}
// vkGetPhysicalDeviceProperties2(physicalDevice, VkPhysicalDeviceProperties2*)
void I_vulkan_1_dll_vkGetPhysicalDeviceProperties2(CPU *c) {
    VkPhysicalDeviceProperties2 *p = PTR(A1);
    fill_props(&p->properties);
    fill_props_chain(p->pNext);
}

static void fill_features(VkPhysicalDeviceFeatures *f) {
    memset(f, 0, sizeof *f);
    f->fullDrawIndexUint32 = f->imageCubeArray = f->independentBlend = f->sampleRateShading = f->dualSrcBlend = VK_TRUE;
    f->multiDrawIndirect = f->drawIndirectFirstInstance = f->depthClamp = f->depthBiasClamp = f->fillModeNonSolid = VK_TRUE;
    f->samplerAnisotropy = f->textureCompressionBC = f->occlusionQueryPrecise = VK_TRUE;
    f->vertexPipelineStoresAndAtomics = f->fragmentStoresAndAtomics = VK_TRUE;
    f->shaderImageGatherExtended = f->shaderStorageImageExtendedFormats = f->shaderStorageImageWriteWithoutFormat = VK_TRUE;
    f->shaderUniformBufferArrayDynamicIndexing = f->shaderSampledImageArrayDynamicIndexing = VK_TRUE;
    f->shaderStorageBufferArrayDynamicIndexing = f->shaderStorageImageArrayDynamicIndexing = VK_TRUE;
    f->shaderClipDistance = f->shaderInt64 = f->shaderInt16 = f->shaderResourceMinLod = VK_TRUE;
    f->variableMultisampleRate = f->inheritedQueries = VK_TRUE;
    // not offered: geometry / tessellation shaders, depth bounds, logic ops, wide lines, float64, cull distances,
    // pipeline statistics, sparse residency (until the engine's sparse use is understood)
}
static void fill_features_chain(void *next) {
    for (Chain *s = next; s; s = s->pNext) switch (s->sType) {
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES: {
        VkPhysicalDeviceDescriptorIndexingFeatures *f = (void *)s;
        f->shaderSampledImageArrayNonUniformIndexing = f->shaderStorageBufferArrayNonUniformIndexing = VK_TRUE;
        f->shaderUniformTexelBufferArrayDynamicIndexing = f->shaderStorageTexelBufferArrayDynamicIndexing = VK_TRUE;
        f->descriptorBindingSampledImageUpdateAfterBind = f->descriptorBindingStorageBufferUpdateAfterBind = VK_TRUE;
        f->descriptorBindingUpdateUnusedWhilePending = f->descriptorBindingPartiallyBound = VK_TRUE;
        f->descriptorBindingVariableDescriptorCount = f->runtimeDescriptorArray = VK_TRUE;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES:
        ((VkPhysicalDeviceShaderFloat16Int8Features *)s)->shaderFloat16 = VK_TRUE;
        ((VkPhysicalDeviceShaderFloat16Int8Features *)s)->shaderInt8 = VK_TRUE;
        break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES: {
        VkPhysicalDevice16BitStorageFeatures *f = (void *)s;
        f->storageBuffer16BitAccess = f->uniformAndStorageBuffer16BitAccess = f->storagePushConstant16 = VK_TRUE;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_8BIT_STORAGE_FEATURES: {
        VkPhysicalDevice8BitStorageFeatures *f = (void *)s;
        f->storageBuffer8BitAccess = f->uniformAndStorageBuffer8BitAccess = f->storagePushConstant8 = VK_TRUE;
        break; }
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PRIORITY_FEATURES_EXT:
        ((VkPhysicalDeviceMemoryPriorityFeaturesEXT *)s)->memoryPriority = VK_TRUE; break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ACCELERATION_STRUCTURE_FEATURES_KHR:
        ((VkPhysicalDeviceAccelerationStructureFeaturesKHR *)s)->accelerationStructure = rn_rt_enabled(); break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RAY_TRACING_PIPELINE_FEATURES_KHR:
        ((VkPhysicalDeviceRayTracingPipelineFeaturesKHR *)s)->rayTracingPipeline = rn_rt_enabled();
        ((VkPhysicalDeviceRayTracingPipelineFeaturesKHR *)s)->rayTraversalPrimitiveCulling = rn_rt_enabled(); break;
    case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES:
        ((VkPhysicalDeviceBufferDeviceAddressFeatures *)s)->bufferDeviceAddress = rn_rt_enabled(); break;
    default: RN_LOG("features2: struct type %d left as the engine gave it\n", s->sType); break;
    }
}
// vkGetPhysicalDeviceFeatures2(physicalDevice, VkPhysicalDeviceFeatures2*)
void I_vulkan_1_dll_vkGetPhysicalDeviceFeatures2(CPU *c) {
    VkPhysicalDeviceFeatures2 *f = PTR(A1);
    fill_features(&f->features);
    fill_features_chain(f->pNext);
}

// vkGetPhysicalDeviceQueueFamilyProperties(physicalDevice, count, props): one family that does everything, with a
// queue each for the engine's graphics, async compute and transfer work (each an MTLCommandQueue)
void I_vulkan_1_dll_vkGetPhysicalDeviceQueueFamilyProperties(CPU *c) {
    uint32_t *count = PTR(A1);
    if (!A2) { *count = 1; return; }
    if (!*count) return;
    VkQueueFamilyProperties *q = PTR(A2);
    q->queueFlags = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT;
    q->queueCount = RN_QUEUES;
    q->timestampValidBits = 64;
    q->minImageTransferGranularity = (VkExtent3D){1, 1, 1};
    *count = 1;
}
// vkGetPhysicalDeviceMemoryProperties(physicalDevice, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceMemoryProperties(CPU *c) {
    VkPhysicalDeviceMemoryProperties *m = PTR(A1);
    memset(m, 0, sizeof *m);
    m->memoryHeapCount = 1;
    m->memoryHeaps[0] = (VkMemoryHeap){rn_gpu.working_set, VK_MEMORY_HEAP_DEVICE_LOCAL_BIT};
    m->memoryTypeCount = RN_MEM_TYPES;
    m->memoryTypes[RN_MEM_PRIVATE] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0};
    m->memoryTypes[RN_MEM_SHARED] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                                   VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0};
    m->memoryTypes[RN_MEM_CACHED] = (VkMemoryType){VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                                                   VK_MEMORY_PROPERTY_HOST_CACHED_BIT, 0};
}
// vkGetPhysicalDeviceFormatProperties(physicalDevice, format, props)
void I_vulkan_1_dll_vkGetPhysicalDeviceFormatProperties(CPU *c) {
    VkFormat f = (VkFormat)(uint32_t)A1;
    VkFormatProperties *p = PTR(A2);
    p->linearTilingFeatures = rn_format_features(f, 0);
    p->optimalTilingFeatures = rn_format_features(f, 1);
    p->bufferFeatures = rn_buffer_format_features(f);
    if (rn_rt_enabled() && (f == 91 || f == 97 || f == 103 || f == 106 || f == 83))
        p->bufferFeatures |= 0x20000000; // VK_FORMAT_FEATURE_ACCELERATION_STRUCTURE_VERTEX_BUFFER_BIT_KHR
}
void I_vulkan_1_dll_vkGetPhysicalDeviceFormatProperties2KHR(CPU *c) {
    VkFormat f = (VkFormat)(uint32_t)A1;
    VkFormatProperties *p = &((VkFormatProperties2 *)PTR(A2))->formatProperties;
    p->linearTilingFeatures = rn_format_features(f, 0);
    p->optimalTilingFeatures = rn_format_features(f, 1);
    p->bufferFeatures = rn_buffer_format_features(f);
    if (rn_rt_enabled() && (f == 91 || f == 97 || f == 103 || f == 106 || f == 83))
        p->bufferFeatures |= 0x20000000; // VK_FORMAT_FEATURE_ACCELERATION_STRUCTURE_VERTEX_BUFFER_BIT_KHR
}

// ---------------- the window ----------------
extern uint64_t rt_last_surface_hwnd;          // rn_host.c: gamepad and scripted input go to this window
void *rt_window_metal_layer(uint64_t hwnd);    // framework window.c: the HWND's CAMetalLayer
// VkWin32SurfaceCreateInfoKHR (vulkan_win32.h needs windows.h): sType +0, pNext +8, flags +16, hinstance +24, hwnd +32
typedef struct { VkStructureType sType; const void *pNext; VkFlags flags; void *hinstance, *hwnd; } Win32SurfaceInfo;
// vkCreateWin32SurfaceKHR(instance, VkWin32SurfaceCreateInfoKHR*, alloc, *surface)
void I_vulkan_1_dll_vkCreateWin32SurfaceKHR(CPU *c) {
    const Win32SurfaceInfo *ci = PTR(A1);
    uint64_t hwnd = (uint64_t)(uintptr_t)ci->hwnd;
    void *layer = rt_window_metal_layer(hwnd);
    if (!layer) { RN_LOG("vkCreateWin32SurfaceKHR: no CAMetalLayer for HWND 0x%llx\n", (unsigned long long)hwnd); RET(VK_ERROR_INITIALIZATION_FAILED); return; }
    RnSurface *s = calloc(1, sizeof *s);
    s->hwnd = hwnd; s->layer = layer;
    ((__bridge CAMetalLayer *)layer).device = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    rt_last_surface_hwnd = hwnd;
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RN_LOG("surface: HWND 0x%llx -> CAMetalLayer\n", (unsigned long long)hwnd);
    RET(VK_SUCCESS);
}
// vkGetPhysicalDeviceSurfaceSupportKHR(physicalDevice, family, surface, *supported)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceSupportKHR(CPU *c) { *(VkBool32 *)PTR(A3) = VK_TRUE; RET(VK_SUCCESS); }
static void surface_caps(const RnSurface *s, VkSurfaceCapabilitiesKHR *p) {
    CGSize sz = ((__bridge CAMetalLayer *)s->layer).drawableSize;
    memset(p, 0, sizeof *p);
    p->minImageCount = 2; p->maxImageCount = 3;
    p->currentExtent = (VkExtent2D){(uint32_t)sz.width, (uint32_t)sz.height};
    p->minImageExtent = (VkExtent2D){1, 1};
    p->maxImageExtent = (VkExtent2D){16384, 16384};
    p->maxImageArrayLayers = 1;
    p->supportedTransforms = p->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    p->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    p->supportedUsageFlags = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                             VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
}
// vkGetPhysicalDeviceSurfaceCapabilitiesKHR(physicalDevice, surface, *caps)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceCapabilitiesKHR(CPU *c) { surface_caps(PTR(A1), PTR(A2)); RET(VK_SUCCESS); }
// vkGetPhysicalDeviceSurfaceCapabilities2KHR(physicalDevice, VkPhysicalDeviceSurfaceInfo2KHR*, VkSurfaceCapabilities2KHR*)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceCapabilities2KHR(CPU *c) {
    const VkPhysicalDeviceSurfaceInfo2KHR *si = PTR(A1);
    surface_caps((const RnSurface *)(uintptr_t)si->surface, &((VkSurfaceCapabilities2KHR *)PTR(A2))->surfaceCapabilities);
    RET(VK_SUCCESS);
}
// vkGetPhysicalDeviceSurfaceFormatsKHR(physicalDevice, surface, count, formats)
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfaceFormatsKHR(CPU *c) {
    static const VkSurfaceFormatKHR fmts[] = {
        {VK_FORMAT_B8G8R8A8_UNORM, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR}, {VK_FORMAT_B8G8R8A8_SRGB, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR},
        {VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_COLOR_SPACE_SRGB_NONLINEAR_KHR},
        {VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_COLOR_SPACE_HDR10_ST2084_EXT},
    };
    uint32_t *count = PTR(A2), n = N(fmts);
    if (!A3) { *count = n; RET(VK_SUCCESS); return; }
    uint32_t k = *count < n ? *count : n;
    memcpy(PTR(A3), fmts, k * sizeof *fmts); *count = k;
    RET(k < n ? VK_INCOMPLETE : VK_SUCCESS);
}
// vkGetPhysicalDeviceSurfacePresentModesKHR(physicalDevice, surface, count, modes): vsync, no vsync, adaptive
void I_vulkan_1_dll_vkGetPhysicalDeviceSurfacePresentModesKHR(CPU *c) {
    static const VkPresentModeKHR modes[] = {VK_PRESENT_MODE_FIFO_KHR, VK_PRESENT_MODE_IMMEDIATE_KHR, VK_PRESENT_MODE_FIFO_RELAXED_KHR};
    uint32_t *count = PTR(A2), n = N(modes);
    if (!A3) { *count = n; RET(VK_SUCCESS); return; }
    uint32_t k = *count < n ? *count : n;
    memcpy(PTR(A3), modes, k * sizeof *modes); *count = k;
    RET(k < n ? VK_INCOMPLETE : VK_SUCCESS);
}

// ---------------- device and queues ----------------
// vkCreateDevice(physicalDevice, VkDeviceCreateInfo*, alloc, *device): one MTLCommandQueue per queue the engine asks for
void I_vulkan_1_dll_vkCreateDevice(CPU *c) {
    const VkDeviceCreateInfo *ci = PTR(A1);
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    uint32_t nq = 0;
    for (uint32_t i = 0; i < ci->queueCreateInfoCount; i++) nq += ci->pQueueCreateInfos[i].queueCount;
    for (uint32_t i = 0; i < RN_QUEUES; i++) if (!rn_gpu.queues[i].mtl) {
        id<MTLCommandQueue> q = [d newCommandQueueWithMaxCommandBufferCount:256];
        q.label = [NSString stringWithFormat:@"engine queue %u", i];
        rn_gpu.queues[i].mtl = RN_RETAIN(q); rn_gpu.queues[i].index = i;
    }
    rn_mtl_init();
    {   // the performance overlay's API line, "Vulkan %s" (the version): "Metal 4" or "Metal 3" (%.0s prints nothing;
        // the string has 16 bytes before the next)
        char *f = PTR(GA(0x142e4cc18, 0x142e561a8));
        if (!memcmp(f, "Vulkan %s", 10)) memcpy(f, rn_m4 ? "Metal 4%.0s" : "Metal 3%.0s", 12);
    }
    RN_LOG("vkCreateDevice: %u queues, %u extensions\n", nq, ci->enabledExtensionCount);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) RN_LOG("  device extension %s\n", ci->ppEnabledExtensionNames[i]);
    rn_gpu.device_created = true;
    *(uint64_t *)PTR(A3) = RN_TOKEN(&rn_gpu);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyDevice(CPU *c) { }
// vkGetDeviceQueue(device, family, index, *queue)
void I_vulkan_1_dll_vkGetDeviceQueue(CPU *c) {
    uint32_t i = (uint32_t)A2;
    *(uint64_t *)PTR(A3) = i < RN_QUEUES ? RN_TOKEN(&rn_gpu.queues[i]) : 0;
}

// ---------------- residency ----------------
// Every texture, heap and buffer the renderer allocates is in one residency set attached to the engine's queues, so a
// shader can reach any of them through an argument buffer (the engine's bindless texture table has tens of thousands)
// without a useResource per draw. Changes are committed once per command buffer opened (rn_resident_commit).
static id<MTLResidencySet> resident;
static pthread_mutex_t resident_mu = PTHREAD_MUTEX_INITIALIZER;
static bool resident_dirty;
static void resident_init(void) {
    if (resident) return;
    MTLResidencySetDescriptor *d = [MTLResidencySetDescriptor new];
    d.label = @"engine resources"; d.initialCapacity = 16384;
    NSError *err = nil;
    resident = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newResidencySetWithDescriptor:d error:&err];
    if (!resident) { RN_LOG("residency set: %s\n", err.localizedDescription.UTF8String); return; }
    for (int i = 0; i < RN_QUEUES; i++) if (rn_gpu.queues[i].mtl) [RN_OBJ(id<MTLCommandQueue>, rn_gpu.queues[i].mtl) addResidencySet:resident];
    rn_mtl_init();   // (the device's queues exist by now)
    rn_mtl_residency((__bridge void *)resident);
}
void rn_resident(void *allocation, bool add) {
    if (!allocation) return;
    pthread_mutex_lock(&resident_mu);
    resident_init();
    id<MTLAllocation> a = RN_OBJ(id<MTLAllocation>, allocation);
    if (add) [resident addAllocation:a]; else [resident removeAllocation:a];
    resident_dirty = true;
    pthread_mutex_unlock(&resident_mu);
}
void rn_resident_commit(void) {
    if (!resident_dirty) return;
    pthread_mutex_lock(&resident_mu);
    if (resident_dirty) { [resident commit]; resident_dirty = false; }
    pthread_mutex_unlock(&resident_mu);
}

// vkSetHdrMetadataEXT(device, count, swapchains, metadata): the mastering luminance, for the layer's EDR metadata
// (applied at the next swap chain recreate, rn_frame.m)
extern float rn_hdr_max_nits, rn_hdr_min_nits;
void I_vulkan_1_dll_vkSetHdrMetadataEXT(CPU *c) {
    const VkHdrMetadataEXT *m = PTR(A3);
    if (A1 && m && m->maxLuminance > 0) { rn_hdr_max_nits = m->maxLuminance; rn_hdr_min_nits = m->minLuminance; }
}

#if TARGET_OS_IPHONE
// Metal's own count of what the app has allocated on the GPU (ios/runtime/boot_ios.m logs it next to the process footprint)
uint64_t rn_gpu_allocated_bytes(void) { return rn_gpu.mtl ? (uint64_t)[(id<MTLDevice>)(__bridge id)rn_gpu.mtl currentAllocatedSize] : 0; }
#endif
