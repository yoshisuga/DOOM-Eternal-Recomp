// Images, image views and samplers: MTLTextures placed in the engine's memory heaps, texture views, MTLSamplerStates.
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

// ---------------- images ----------------
static MTLTextureUsage usage_of(VkImageUsageFlags u, VkImageCreateFlags f, MTLPixelFormat pf) {
    MTLTextureUsage m = MTLTextureUsageShaderRead;   // sampled, copied from, or read in a shader: always readable
    if (u & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT))
        m |= MTLTextureUsageRenderTarget;
    if (u & VK_IMAGE_USAGE_STORAGE_BIT) {
        m |= MTLTextureUsageShaderWrite;
        // texture atomics: Metal allows them on single-channel 32-bit integer formats only (Vulkan's atomic storage images)
        if (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint) m |= MTLTextureUsageShaderAtomic;
    }
    if (f & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT) m |= MTLTextureUsagePixelFormatView;
    return m;
}
static MTLTextureDescriptor *desc_of(const VkImageCreateInfo *ci, MTLPixelFormat pf) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.pixelFormat = pf;
    d.width = ci->extent.width; d.height = ci->extent.height; d.depth = ci->extent.depth;
    d.mipmapLevelCount = ci->mipLevels;
    d.sampleCount = ci->samples;
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage_of(ci->usage, ci->flags, pf);
    uint32_t layers = ci->arrayLayers;
    bool cube = (ci->flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT) && layers % 6 == 0;
    switch (ci->imageType) {
    case VK_IMAGE_TYPE_3D: d.textureType = MTLTextureType3D; break;
    case VK_IMAGE_TYPE_1D:   // as 2D (Apple GPUs: 1D textures can't have mips or be render targets)
    default:
        if (ci->samples > 1) d.textureType = layers > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample;
        else if (cube) { d.textureType = layers > 6 ? MTLTextureTypeCubeArray : MTLTextureTypeCube; layers /= 6; }
        else d.textureType = layers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
        break;
    }
    d.arrayLength = layers;
    // the engine's depth buffers it never reads back stay on chip: decided per render pass later, not here
    return d;
}
// vkCreateImage(device, VkImageCreateInfo*, alloc, *image)
void I_vulkan_1_dll_vkCreateImage(CPU *c) {
    const VkImageCreateInfo *ci = PTR(A1);
    MTLPixelFormat pf = (MTLPixelFormat)rn_mtl_format(ci->format);
    if (!pf) { RN_LOG("vkCreateImage: format %d has no Metal equivalent\n", ci->format); RET(VK_ERROR_FORMAT_NOT_SUPPORTED); return; }
    if (ci->flags & VK_IMAGE_CREATE_SPARSE_BINDING_BIT) RN_LOG("vkCreateImage: sparse image %ux%u (sparse residency not implemented)\n", ci->extent.width, ci->extent.height);
    RnImage *im = calloc(1, sizeof *im);
    im->ci = *ci; im->ci.pNext = NULL; im->ci.pQueueFamilyIndices = NULL;
    im->format = (uint32_t)pf;
    MTLTextureDescriptor *d = desc_of(ci, pf);
    MTLSizeAndAlign sa = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) heapTextureSizeAndAlignWithDescriptor:d];
    im->size = sa.size; im->align = sa.align;
    if (rn_untracked()) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    im->desc = RN_RETAIN(d);
    *(uint64_t *)PTR(A3) = RN_TOKEN(im);
    RET(VK_SUCCESS);
}
// vkDestroyImage(device, image, alloc)
void I_vulkan_1_dll_vkDestroyImage(CPU *c) {
    RnImage *im = PTR(A1);
    if (!im) return;
    extern _Atomic int64_t rn_mem_placed_img, rn_mem_own_tex;
    if (im->tex) { if (im->mem) rn_mem_placed_img -= im->size; else if (!im->uncounted) rn_mem_own_tex -= im->size; }
    if (im->tex && im->mem && im->mem->deferred) { extern void rn_mem_bind_bytes(RnMemory *, int64_t); rn_mem_bind_bytes(im->mem, -(int64_t)im->size); }
    if (im->tex && im->mem && im->mem->deferred && !rn_m4) rn_resident(im->tex, false);
    if (rn_m4) { rn_defer_retire(im->tex); im->tex = NULL; }   // Metal 4 command buffers don't keep it alive
    else { rn_resident(im->tex, false); RN_RELEASE(im->tex); }
    RN_RELEASE(im->desc);
    free(im);
}
// vkGetImageMemoryRequirements(device, image, VkMemoryRequirements*): device-local only (textures live in heaps)
void I_vulkan_1_dll_vkGetImageMemoryRequirements(CPU *c) {
    RnImage *im = PTR(A1);
    VkMemoryRequirements *r = PTR(A2);
    r->size = im->size; r->alignment = im->align; r->memoryTypeBits = 1u << RN_MEM_PRIVATE;
}
// vkBindImageMemory(device, image, memory, offset)
void I_vulkan_1_dll_vkBindImageMemory(CPU *c) {
    RnImage *im = PTR(A1); RnMemory *m = PTR(A2); VkDeviceSize off = A3;
    if (!m || (!m->heap && !m->deferred)) { RN_LOG("vkBindImageMemory: memory type %u is not a heap\n", m ? m->type : 99); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
    uint64_t t0_rn_cost_tex = rn_now();
    id<MTLTexture> t = m->deferred ? [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:RN_OBJ(MTLTextureDescriptor *, im->desc)]   // (a texture of its own)
                                   : [RN_OBJ(id<MTLHeap>, m->heap) newTextureWithDescriptor:RN_OBJ(MTLTextureDescriptor *, im->desc) offset:off];
    rn_cost(RN_COST_TEX, t0_rn_cost_tex);
    if (!t) { RN_LOG("vkBindImageMemory: placing a %ux%u image at %llu failed\n", im->ci.extent.width, im->ci.extent.height, (unsigned long long)off); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
    if (im->tex && im->mem && im->mem->deferred) { extern void rn_mem_bind_bytes(RnMemory *, int64_t); rn_mem_bind_bytes(im->mem, -(int64_t)im->size); rn_defer_retire(im->tex); }
    else if (im->tex) rn_defer_release(im->tex);
    if (m->deferred) { extern void rn_mem_bind_bytes(RnMemory *, int64_t); rn_resident((__bridge void *)t, true); rn_mem_bind_bytes(m, (int64_t)im->size); }
    { extern _Atomic int64_t rn_mem_placed_img, rn_mem_own_tex; if (!im->tex || !im->mem) rn_mem_placed_img += im->size;
      if (im->tex && !im->mem && !im->uncounted) rn_mem_own_tex -= im->size; im->uncounted = false; }
    im->tex = RN_RETAIN(t); im->mem = m; im->offset = off;
    rn_zero_texture(im->tex);
    RET(VK_SUCCESS);
}

// ---------------- image views ----------------
static MTLTextureSwizzle swz(VkComponentSwizzle s, MTLTextureSwizzle identity) {
    switch (s) {
    case VK_COMPONENT_SWIZZLE_ZERO: return MTLTextureSwizzleZero;
    case VK_COMPONENT_SWIZZLE_ONE: return MTLTextureSwizzleOne;
    case VK_COMPONENT_SWIZZLE_R: return MTLTextureSwizzleRed;
    case VK_COMPONENT_SWIZZLE_G: return MTLTextureSwizzleGreen;
    case VK_COMPONENT_SWIZZLE_B: return MTLTextureSwizzleBlue;
    case VK_COMPONENT_SWIZZLE_A: return MTLTextureSwizzleAlpha;
    default: return identity;
    }
}
static MTLTextureType view_type(VkImageViewType t, uint32_t samples) {
    switch (t) {
    case VK_IMAGE_VIEW_TYPE_3D: return MTLTextureType3D;
    case VK_IMAGE_VIEW_TYPE_CUBE: return MTLTextureTypeCube;
    case VK_IMAGE_VIEW_TYPE_CUBE_ARRAY: return MTLTextureTypeCubeArray;
    case VK_IMAGE_VIEW_TYPE_1D_ARRAY: case VK_IMAGE_VIEW_TYPE_2D_ARRAY:
        return samples > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DArray;
    default: return samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    }
}
// vkCreateImageView(device, VkImageViewCreateInfo*, alloc, *view)
void I_vulkan_1_dll_vkCreateImageView(CPU *c) {
    const VkImageViewCreateInfo *ci = PTR(A1);
    RnImage *im = (RnImage *)(uintptr_t)ci->image;
    RnImageView *v = calloc(1, sizeof *v);
    v->image = im; v->ci = *ci; v->ci.pNext = NULL;
    id<MTLTexture> t = RN_OBJ(id<MTLTexture>, im->tex);
    if (!t) { RN_LOG("vkCreateImageView: image has no memory bound\n"); free(v); RET(VK_ERROR_INITIALIZATION_FAILED); return; }
    MTLPixelFormat pf = (MTLPixelFormat)rn_mtl_format(ci->format);
    // depth/stencil formats viewed as one aspect
    if (pf == MTLPixelFormatDepth32Float_Stencil8 && ci->subresourceRange.aspectMask == VK_IMAGE_ASPECT_STENCIL_BIT) pf = MTLPixelFormatX32_Stencil8;
    VkImageSubresourceRange r = ci->subresourceRange;
    uint32_t levels = r.levelCount == VK_REMAINING_MIP_LEVELS ? im->ci.mipLevels - r.baseMipLevel : r.levelCount;
    uint32_t layers = r.layerCount == VK_REMAINING_ARRAY_LAYERS ? im->ci.arrayLayers - r.baseArrayLayer : r.layerCount;
    if (im->ci.imageType == VK_IMAGE_TYPE_3D) layers = 1;
    MTLTextureType tt = view_type(ci->viewType, im->ci.samples);
    MTLTextureSwizzleChannels sw = {swz(ci->components.r, MTLTextureSwizzleRed), swz(ci->components.g, MTLTextureSwizzleGreen),
                                    swz(ci->components.b, MTLTextureSwizzleBlue), swz(ci->components.a, MTLTextureSwizzleAlpha)};
    bool identity = sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen && sw.blue == MTLTextureSwizzleBlue &&
                    sw.alpha == MTLTextureSwizzleAlpha;
    if (pf == t.pixelFormat && tt == t.textureType && identity && r.baseMipLevel == 0 && levels == t.mipmapLevelCount &&
        r.baseArrayLayer == 0 && layers == im->ci.arrayLayers) {
        v->tex = RN_RETAIN(t);   // the whole image as it is
    } else {
        id<MTLTexture> tv = [t newTextureViewWithPixelFormat:pf textureType:tt levels:NSMakeRange(r.baseMipLevel, levels)
                                                      slices:NSMakeRange(r.baseArrayLayer, layers) swizzle:sw];
        if (!tv) { RN_LOG("vkCreateImageView: no view (format %d, type %d)\n", ci->format, ci->viewType); free(v); RET(VK_ERROR_FORMAT_NOT_SUPPORTED); return; }
        v->tex = RN_RETAIN(tv);
    }
    *(uint64_t *)PTR(A3) = RN_TOKEN(v);
    RET(VK_SUCCESS);
}
// (a view's or sampler's resource id may be in argument buffers of command buffers recorded or in flight, which
// don't keep it alive: released once those have run)
void I_vulkan_1_dll_vkDestroyImageView(CPU *c) { RnImageView *v = PTR(A1); if (v) { rn_defer_release(v->tex); free(v); } }

// ---------------- samplers ----------------
static MTLSamplerAddressMode address(VkSamplerAddressMode m) {
    switch (m) {
    case VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
    case VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE: return MTLSamplerAddressModeClampToEdge;
    case VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor;
    case VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}
// vkCreateSampler(device, VkSamplerCreateInfo*, alloc, *sampler)
void I_vulkan_1_dll_vkCreateSampler(CPU *c) {
    const VkSamplerCreateInfo *ci = PTR(A1);
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.minFilter = ci->minFilter == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.magFilter = ci->magFilter == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    d.mipFilter = ci->mipmapMode == VK_SAMPLER_MIPMAP_MODE_LINEAR ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    d.sAddressMode = address(ci->addressModeU); d.tAddressMode = address(ci->addressModeV); d.rAddressMode = address(ci->addressModeW);
    d.maxAnisotropy = ci->anisotropyEnable ? (NSUInteger)(ci->maxAnisotropy < 1 ? 1 : ci->maxAnisotropy > 16 ? 16 : ci->maxAnisotropy) : 1;
    d.lodMinClamp = ci->minLod; d.lodMaxClamp = ci->maxLod;
    if (ci->compareEnable) d.compareFunction = (MTLCompareFunction)rn_compare(ci->compareOp);
    switch (ci->borderColor) {
    case VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE: case VK_BORDER_COLOR_INT_OPAQUE_WHITE: d.borderColor = MTLSamplerBorderColorOpaqueWhite; break;
    case VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK: case VK_BORDER_COLOR_INT_OPAQUE_BLACK: d.borderColor = MTLSamplerBorderColorOpaqueBlack; break;
    default: d.borderColor = MTLSamplerBorderColorTransparentBlack; break;
    }
    d.supportArgumentBuffers = YES;   // id Tech 7's descriptor sets become argument buffers
    if (@available(macOS 26.0, *)) { if (rn_lod_bias()) d.lodBias = ci->mipLodBias; }   // the engine biases its material samplers (-1: a mip sharper, for its TAA)
    RnSampler *s = calloc(1, sizeof *s);
    s->mtl = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSamplerStateWithDescriptor:d]);
    s->ci = *ci; s->ci.pNext = NULL;
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroySampler(CPU *c) { RnSampler *s = PTR(A1); if (s) { rn_defer_release(s->mtl); free(s); } }

// VkCompareOp -> MTLCompareFunction
uint32_t rn_compare(VkCompareOp op) {
    static const MTLCompareFunction m[] = {MTLCompareFunctionNever, MTLCompareFunctionLess, MTLCompareFunctionEqual,
        MTLCompareFunctionLessEqual, MTLCompareFunctionGreater, MTLCompareFunctionNotEqual, MTLCompareFunctionGreaterEqual,
        MTLCompareFunctionAlways};
    return (uint32_t)(op <= VK_COMPARE_OP_ALWAYS ? m[op] : MTLCompareFunctionAlways);
}
