// The renderer's objects behind the engine's Vulkan handles (each handle is a pointer to one of these).
#pragma once
#include "rn.h"

typedef struct RnMemory {
    VkDeviceSize size;
    uint32_t type;
    void *buffer;   // shared types: id<MTLBuffer>
    void *heap;     // RN_MEM_PRIVATE: id<MTLHeap> (placement)
    void *map;      // shared types: [buffer contents]
    _Bool deferred; // RN_MEM_PRIVATE without a heap (rn_mem_deferred): each resource bound into it is a Metal resource of its own
    _Atomic long long bound;   // deferred: bytes bound into it now (more than its size: the engine aliases resources in it)
} RnMemory;
_Bool rn_mem_deferred(void);

struct RnOwnSparse;
typedef struct RnBuffer {
    VkDeviceSize size;
    VkBufferUsageFlags usage;
    RnMemory *mem;
    void *mtl;              // id<MTLBuffer>: placed in the heap (owned), or the shared allocation's (borrowed)
    VkDeviceSize offset;    // of the data within mtl
    void *gpu_of; uint64_t gpu;   // mtl's gpuAddress, cached for the draw path (recomputed when mtl changes)
    uint64_t heap_off;      // placed in its memory's heap: at this offset
    bool sparse;            // a Metal 4 placement sparse buffer: the engine binds its pages (vkQueueBindSparse)
    uint64_t fake;          // a sparse buffer whose Metal buffer is put off: the address the engine was given for it (rn_addr_real)
    struct RnOwnSparse *own; // a sparse buffer whose pages we map ourselves, where the engine has bound something (rn_resource.m)
    bool unres;             // a sparse buffer backed whole that the engine has bound nothing into yet: not resident (free)
} RnBuffer;
// debugging the sparse buffers (RT_RN_SPARSE=1): logs a use of pages the engine never bound
extern int rn_nsparse;
void rn_buffer_back(RnBuffer *b);   // rn_resource.m
uint64_t rn_addr_real(uint64_t a);   // rn_resource.m: a device address the engine holds -> the Metal address (0: nothing there yet)
void rn_sparse_check_(void *mtl, uint64_t off, uint64_t size, const char *what);
#define rn_sparse_check(mtl, off, size, what) do { if (rn_nsparse) rn_sparse_check_((mtl), (off), (size), (what)); } while (0)

typedef struct RnImage {
    VkImageCreateInfo ci;   // the engine's create info (pNext and queue family list dropped)
    uint32_t format;        // MTLPixelFormat
    void *desc;             // MTLTextureDescriptor (for placing it at bind time)
    void *tex;              // id<MTLTexture>, once bound
    RnMemory *mem;
    VkDeviceSize offset, size, align;
    bool uncounted;         // shares a heap of ours with an image already counted (the memory report)
} RnImage;

typedef struct RnImageView {
    RnImage *image;
    VkImageViewCreateInfo ci;
    void *tex;              // id<MTLTexture>: a texture view, or the image's texture when the view is the whole image
    void *rid_of; uint64_t rid;   // tex's gpuResourceID, cached for the draw path (recomputed when tex changes)
} RnImageView;

// a view of the whole image as it is (rn_image_native.m)
uint64_t rn_view_whole(RnImage *im, uint32_t api_format);

typedef struct RnSampler { void *mtl; VkSamplerCreateInfo ci; void *rid_of; uint64_t rid; } RnSampler;   // mtl: id<MTLSamplerState>

typedef struct RnCmdPool { uint32_t family; } RnCmdPool;
// An engine command buffer (a render context segment, ctx + 8*(0x88 + frame + 2*segment)): the Metal command buffer
// it records into between the engine opening and closing it (rn_frame.m), and the encoder open on it.
enum { RN_ENC_NONE, RN_ENC_RENDER, RN_ENC_COMPUTE, RN_ENC_BLIT, RN_ENC_ACCEL };
typedef struct RnCmd {
    void *magic; RnCmdPool *pool; uint32_t level;
    void *mtl;          // id<MTLCommandBuffer> while open
    struct RnGpuSpan *span;
    int prof;           // RT_RN_GPUPROF: the open encoder's sample pair (rn_debug.m), -1 none   // rn_frame.m: where its execution falls on the GPU-busy clock (timestamps, rn_query.m)
    void *enc;          // id<MTLCommandEncoder>
    void *pend_rp;      // MTLRenderPassDescriptor of a render pass opened but not started yet (rn_pass.m: started at its
                        // first draw or clear, dropped if it ends with neither); enc_kind is RN_ENC_RENDER meanwhile
    int enc_kind;
    uint32_t rt_w, rt_h;   // the open render pass's size (scissors are clamped to it)
    uint32_t rt_color[8], rt_depth, rt_stencil, rt_samples;   // and its formats (MTLPixelFormat)
    // the render state last set on the open render encoder (rn_draw.m skips repeats); rs_valid 0: unknown
    struct { bool valid, ring; void *pipe, *dss; uint32_t raster, sref; int32_t vp[4], sc[4]; float bias[2]; } rs;
    // RT_RN_DUMP_FRAME (rn_debug.m): the open encoder's targets (unretained) and what it recorded
    void *dbg_tex[8]; void *dbg_depth; uint32_t dbg_draws, dbg_skipped; uint64_t dbg_ctx; uint8_t dbg_clear;
    // the ray tracing bind point (rn_rt.m): pipeline and descriptor sets
    void *rt_pipe; void *rt_sets[8];
    void *at[3];        // Metal 4: its encoders' argument tables (vertex, fragment, compute; rn_mtl.m)
} RnCmd;

typedef struct RnSync {
    void *event;                 // id<MTLSharedEvent>
    _Atomic uint64_t next;       // last value handed to a submission
    _Atomic uint64_t target;     // fences: signaled when event >= target (UINT64_MAX: reset, nothing submitted)
    bool fence;
} RnSync;

// ---- descriptors (rn_descriptor.m) ----
// A set layout keeps the engine's bindings; a set keeps what the engine wrote into each binding (resource objects),
// to be encoded into an argument buffer when a draw uses it.
typedef struct RnSetLayout {
    uint32_t nbind;
    VkDescriptorSetLayoutBinding *bind;   // sorted by binding number, pImmutableSamplers dropped
    uint32_t *first;                       // per binding: index of its first slot in RnSet.slot
    uint32_t nslot;                        // total descriptors (array elements)
    uint32_t variable_last;                // the last binding has a variable count (descriptor indexing)
    VkDescriptorSetLayoutCreateFlags flags;
} RnSetLayout;
typedef struct RnSlot {
    VkDescriptorType type;
    void *obj;               // RnImageView / RnBuffer / buffer view (by type)
    RnSampler *sampler;
    VkDeviceSize offset, range;
} RnSlot;
typedef struct RnSet {
    RnSetLayout *layout;
    struct RnPool *pool;
    uint32_t nslot;
    uint64_t version;        // bumped on every write: argument buffers are re-encoded when it changes
    RnSlot slot[];
} RnSet;

// end the open encoder (and, while RT_RN_DUMP_FRAME is capturing, snapshot its targets): rn_debug.m
void rn_enc_end(RnCmd *cmd);
void *rn_render_enc(RnCmd *cmd);   // rn_pass.m: the open render pass's encoder, started now if it was deferred (NULL: none)
const char *rn_dbg_skip_name(void); int rn_dbg_skip_mode(void); void rn_dbg_skip_poll(void);
void rn_zero_texture(void *tex);
// The GPU-busy clock: the sum of every engine command buffer's execution time, so a timestamp pair measures the GPU
// work between them and not the idle gaps while the CPU was still recording (rn_frame.m, read by rn_query.m)
typedef struct RnGpuSpan { _Atomic uint64_t start, end; } RnGpuSpan;
// time spent creating Metal objects, per frame (the hitch log in rn_frame.m): t0 = rn_now() before, rn_cost(kind, t0) after
enum { RN_COST_PIPE, RN_COST_CPIPE, RN_COST_TEX, RN_COST_HEAP, RN_COST_N };
extern _Atomic uint64_t rn_cost_ns[RN_COST_N], rn_cost_cnt[RN_COST_N];
static inline uint64_t rn_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static inline void rn_cost(int k, uint64_t t0) { rn_cost_ns[k] += rn_now() - t0; rn_cost_cnt[k]++; }
void rn_ring_mark(void *event, uint64_t value);   // rn_draw.m: a frame submit, for the argument ring's overrun guard
void rn_order_begin(void *enc, int kind); void rn_order_end(void *enc, int kind);
// Hazard tracking (rn_debug.m): the engine's resources are untracked (RT_RN_TRACKED=1 brings Metal's tracking back).
// Encoders are ordered by the order fence; inside a compute encoder the engine's pipeline barriers become memory
// barriers (rn_cmd_barrier, rn_frame.m).
_Bool rn_untracked(void);
void *rn_order_fence_obj(void);   // the order fence (id<MTLFence>), NULL when ordering is off
void rn_dbg_frame_presented(void);
// GPU pass profiler (RT_RN_GPUPROF=1, rn_debug.m)
_Bool rn_prof_on(void); void rn_prof_render(void *render_pass_desc, RnCmd *cmd); void *rn_prof_compute_encoder(RnCmd *cmd);
void rn_prof_name(RnCmd *cmd, const char *name); _Bool rn_prof_same(RnCmd *cmd, const char *name); void rn_prof_frame(void);
_Bool rn_dbg_capturing(void);
void rn_dbg_present(void *cmdbuf, void *texture);   // snap-now: save presented frames (rn_debug.m)   // a dump frame is being recorded
// texel block of an MTLPixelFormat: width, height, bytes (rn_upload.m)
void rn_block_of(unsigned long mtl_format, uint32_t *bw, uint32_t *bh, uint32_t *bytes);

uint32_t rn_slot_of(const RnSetLayout *l, uint32_t binding, uint32_t element, uint32_t nslot);   // rn_descriptor.m
uint32_t rn_compare(VkCompareOp op);   // MTLCompareFunction (rn_image.m)
