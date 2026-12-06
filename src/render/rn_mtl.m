// Metal 3 / Metal 4 (see rn_mtl.h)
#import <Metal/Metal.h>
#include <pthread.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_pipeline.h"
#include "rn_mtl.h"

bool rn_m4;
static id<MTL4CommandQueue> q4;
static id<MTLDevice> dev(void) { return RN_OBJ(id<MTLDevice>, rn_gpu.mtl); }

void rn_mtl_init(void) {
    static bool done; if (done) return; done = true;
    id<MTLDevice> d = dev();
    bool can = [d supportsFamily:MTLGPUFamilyMetal4];   // rn_m4 itself was decided when the GPU was opened (rn_device.m)
    if (rn_m4) {
        q4 = [d newMTL4CommandQueue];
        if (!q4) rn_m4 = false;
    }
    RN_LOG("Metal: %s\n", rn_m4 ? "Metal 4" : can ? "Metal 3 (RT_RN_METAL3)" : "Metal 3 (the GPU has no Metal 4)");
}
void *rn_mtl_queue4(void) { return (__bridge void *)q4; }
void rn_mtl_residency(void *set) { if (q4 && set) [q4 addResidencySet:RN_OBJ(id<MTLResidencySet>, set)]; }
static id<MTLCommandQueue> q3(void) { return RN_OBJ(id<MTLCommandQueue>, rn_gpu.queues[0].mtl); }

// ---------------- command buffers ----------------
typedef void (^Done)(double, double, NSError *);
@interface RnCB4 : NSObject {
@public
    id<MTL4CommandBuffer> cb;
    id<MTL4CommandAllocator> alloc;
    NSMutableArray<Done> *done;
    uint64_t serial;
}
@end
@implementation RnCB4
@end

// allocators and command buffers come back to their pools once their work has run
static pthread_mutex_t pool_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t live_mu; static uint32_t nlive;
static NSMutableArray *free_alloc, *free_cb;
static id pool_take(NSMutableArray *__strong *list) {
    pthread_mutex_lock(&pool_mu);
    id o = (*list).lastObject;
    if (o) [*list removeLastObject];
    pthread_mutex_unlock(&pool_mu);
    return o;
}
// A pool keeps at most RN_POOL_MAX (RT_RN_POOL_MAX): more are let go. A command buffer's storage and an allocator's
// memory stay at their largest after a reset, and a level load records hundreds at once (~100 MB of Metal storage on iOS).
static uint32_t pool_max(void) {
    static uint32_t m; if (!m) { const char *e = getenv("RT_RN_POOL_MAX"); m = e && atoi(e) > 0 ? (uint32_t)atoi(e) :
#if TARGET_OS_IPHONE
        24;
#else
        1u << 30;
#endif
    }
    return m;
}
static uint64_t pool_dropped;
static void pool_give(NSMutableArray *__strong *list, id o) {
    pthread_mutex_lock(&pool_mu);
    if (!*list) *list = [NSMutableArray new];
    if ((*list).count < pool_max()) [*list addObject:o]; else pool_dropped++;   // (released when o goes)
    pthread_mutex_unlock(&pool_mu);
}
void rn_pool_report(void) {   // (the periodic memory log)
    pthread_mutex_lock(&pool_mu);
    uint64_t bytes = 0; for (id<MTL4CommandAllocator> a in free_alloc) bytes += a.allocatedSize;
    NSUInteger na = free_alloc.count, nc = free_cb.count; uint64_t dropped = pool_dropped;
    pthread_mutex_unlock(&pool_mu);
    pthread_mutex_lock(&live_mu); uint32_t n = nlive; pthread_mutex_unlock(&live_mu);
    if (rn_m4) RN_LOG("command buffers: %u live, %lu allocators (%.1f MB) and %lu command buffers pooled, %llu let go\n",
                      n, (unsigned long)na, bytes / 1048576.0, (unsigned long)nc, (unsigned long long)dropped);
}

// The command buffers that exist (recording, or committed and not finished), by creation order: a deferred release
// waits for every one that existed when it was asked for (they don't retain what they use, and the engine records
// some long before it submits them: a level load, a stalled frame).
static pthread_mutex_t live_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t live[1024], live_next = 1;
static uint64_t live_add(void) {
    pthread_mutex_lock(&live_mu);
    uint64_t s = live_next++; if (nlive < 1024) live[nlive++] = s;
    pthread_mutex_unlock(&live_mu);
    return s;
}
static void live_remove(uint64_t s) {
    pthread_mutex_lock(&live_mu);
    for (uint32_t i = 0; i < nlive; i++) if (live[i] == s) { live[i] = live[--nlive]; break; }
    pthread_mutex_unlock(&live_mu);
}
static uint64_t live_oldest(uint64_t *next) {
    pthread_mutex_lock(&live_mu);
    uint64_t m = live_next; for (uint32_t i = 0; i < nlive; i++) if (live[i] < m) m = live[i];
    if (next) *next = live_next;
    pthread_mutex_unlock(&live_mu);
    return m;
}
void *rn_cb_new(void) {
    if (!rn_m4) return RN_RETAIN([q3() commandBuffer]);
    RnCB4 *w = [RnCB4 new];
    w->alloc = pool_take(&free_alloc) ?: [dev() newCommandAllocator];
    w->cb = pool_take(&free_cb) ?: [dev() newCommandBuffer];
    w->done = [NSMutableArray new];
    w->serial = live_add();
    [w->cb beginCommandBufferWithAllocator:w->alloc];
    return RN_RETAIN(w);
}
void *rn_cb_mtl4(void *cb) { return rn_m4 && cb ? (__bridge void *)((__bridge RnCB4 *)cb)->cb : NULL; }
void rn_cb_done(void *cb, void (^h)(double, double, NSError *)) {
    if (!cb) return;
    if (!rn_m4) {
        [RN_OBJ(id<MTLCommandBuffer>, cb) addCompletedHandler:^(id<MTLCommandBuffer> b) {
            h(b.GPUStartTime, b.GPUEndTime, b.status == MTLCommandBufferStatusError ? b.error : nil);
        }];
        return;
    }
    [((__bridge RnCB4 *)cb)->done addObject:h];
}
static void recycle(RnCB4 *w) {
    live_remove(w->serial);
    [w->alloc reset];
    pool_give(&free_alloc, w->alloc);
    pool_give(&free_cb, w->cb);
    w->alloc = nil; w->cb = nil;
}
void (*rn_cb_hook)(void *cb, bool committed);   // rn_rt.m: a command buffer is committed (in queue order) or dropped
#if TARGET_OS_IPHONE
void rn_ios_gate_wait(void);   // ios/runtime/gpu_gate.c: blocks while the app is inactive (the GPU is not usable then)
#define RN_GATE() rn_ios_gate_wait()
#else
#define RN_GATE() ((void)0)
#endif
void rn_cb_commit(void *cb) {
    if (!cb) return;
    RN_GATE();
    if (rn_cb_hook) rn_cb_hook(cb, true);
    rn_resident_commit();   // what it uses that was made while it recorded
    if (!rn_m4) { [RN_OBJ(id<MTLCommandBuffer>, cb) commit]; CFRelease(cb); return; }
    RnCB4 *w = (__bridge_transfer RnCB4 *)cb;
    [w->cb endCommandBuffer];
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    NSArray<Done> *hs = w->done;
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        for (Done h in hs) h(fb.GPUStartTime, fb.GPUEndTime, fb.error);
        recycle(w);
    }];
    id<MTL4CommandBuffer> one = w->cb;
    [q4 commit:&one count:1 options:o];
}
void rn_cb_drop(void *cb) {
    if (!cb) return;
    if (rn_cb_hook) rn_cb_hook(cb, false);
    if (!rn_m4) { CFRelease(cb); return; }
    RnCB4 *w = (__bridge_transfer RnCB4 *)cb;
    [w->cb endCommandBuffer];
    recycle(w);
}
void rn_queue_signal(void *event, uint64_t value) {
    if (!rn_m4) {
        id<MTLCommandBuffer> cb = [q3() commandBuffer];
        [cb encodeSignalEvent:RN_OBJ(id<MTLSharedEvent>, event) value:value];
        [cb commit];
        return;
    }
    [q4 signalEvent:RN_OBJ(id<MTLSharedEvent>, event) value:value];
}

// ---------------- encoders and bindings ----------------
static id<MTL4ArgumentTable> new_table(void) {
    static MTL4ArgumentTableDescriptor *d; static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [MTL4ArgumentTableDescriptor new];
        d.maxBufferBindCount = 31; d.maxTextureBindCount = 8; d.maxSamplerStateBindCount = 2;
    });
    NSError *err = nil;
    id<MTL4ArgumentTable> t = [dev() newArgumentTableWithDescriptor:d error:&err];
    if (!t) RN_LOG("Metal 4: argument table: %s\n", err.localizedDescription.UTF8String);
    return t;
}
void **rn_spare_tables(void) { static __thread void *at[3]; return at; }
static void *table(void **at, int stage) {   // unretained: the caller bridges it
    if (!at[stage]) at[stage] = RN_RETAIN(new_table());
    return at[stage];
}
#define TABLE(at, stage) ((__bridge id<MTL4ArgumentTable>)table((at) ? (at) : rn_spare_tables(), (stage)))

void *rn_cb_encoder(void *cb, int kind, MTLRenderPassDescriptor *rp, void **at) {
    if (!rn_m4) {
        id<MTLCommandBuffer> b = RN_OBJ(id<MTLCommandBuffer>, cb);
        switch (kind) {
        case RN_ENC_RENDER: return RN_RETAIN([b renderCommandEncoderWithDescriptor:rp]);
        case RN_ENC_COMPUTE: return RN_RETAIN([b computeCommandEncoder]);
        case RN_ENC_BLIT: return RN_RETAIN([b blitCommandEncoder]);
        default: return RN_RETAIN([b accelerationStructureCommandEncoder]);
        }
    }
    id<MTL4CommandBuffer> b = ((__bridge RnCB4 *)cb)->cb;
    if (!at) at = rn_spare_tables();
    if (kind == RN_ENC_RENDER) {
        MTL4RenderPassDescriptor *d = [MTL4RenderPassDescriptor new];
        for (int i = 0; i < 8; i++) if (rp.colorAttachments[i].texture) d.colorAttachments[i] = rp.colorAttachments[i];
        if (rp.depthAttachment.texture) d.depthAttachment = rp.depthAttachment;
        if (rp.stencilAttachment.texture) d.stencilAttachment = rp.stencilAttachment;
        d.renderTargetWidth = rp.renderTargetWidth; d.renderTargetHeight = rp.renderTargetHeight;
        d.defaultRasterSampleCount = rp.defaultRasterSampleCount;
        id<MTL4RenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:d];
        if (!e) return NULL;
        [e setArgumentTable:TABLE(at, RN_VERT) atStages:MTLRenderStageVertex];
        [e setArgumentTable:TABLE(at, RN_FRAG) atStages:MTLRenderStageFragment];
        return RN_RETAIN(e);
    }
    id<MTL4ComputeCommandEncoder> e = [b computeCommandEncoder];
    if (!e) return NULL;
    [e setArgumentTable:TABLE(at, RN_COMP)];
    return RN_RETAIN(e);
}

void rn_bind_buffer(void *enc, void **at, int stage, __unsafe_unretained id<MTLBuffer> b, uint64_t offset, uint32_t index) {
    if (rn_m4) { [TABLE(at, stage) setAddress:b.gpuAddress + offset atIndex:index]; return; }
    if (stage == RN_VERT) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setVertexBuffer:b offset:offset atIndex:index];
    else if (stage == RN_FRAG) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setFragmentBuffer:b offset:offset atIndex:index];
    else [RN_OBJ(id<MTLComputeCommandEncoder>, enc) setBuffer:b offset:offset atIndex:index];
}
void rn_bind_address(void *enc, void **at, int stage, uint64_t address, uint32_t index) {
    [TABLE(at, stage) setAddress:address atIndex:index];
}
uint64_t rn_ring_gpu(uint32_t size, uint8_t **cpu);   // rn_draw.m
void rn_bind_bytes(void *enc, void **at, int stage, const void *bytes, uint32_t length, uint32_t index) {
    if (rn_m4) {
        uint8_t *cpu; uint64_t a = rn_ring_gpu(length, &cpu);
        memcpy(cpu, bytes, length);
        [TABLE(at, stage) setAddress:a atIndex:index];
        return;
    }
    if (stage == RN_VERT) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setVertexBytes:bytes length:length atIndex:index];
    else if (stage == RN_FRAG) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setFragmentBytes:bytes length:length atIndex:index];
    else [RN_OBJ(id<MTLComputeCommandEncoder>, enc) setBytes:bytes length:length atIndex:index];
}
void rn_bind_texture(void *enc, void **at, int stage, __unsafe_unretained id<MTLTexture> t, uint32_t index) {
    if (rn_m4) { [TABLE(at, stage) setTexture:t.gpuResourceID atIndex:index]; return; }
    if (stage == RN_VERT) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setVertexTexture:t atIndex:index];
    else if (stage == RN_FRAG) [RN_OBJ(id<MTLRenderCommandEncoder>, enc) setFragmentTexture:t atIndex:index];
    else [RN_OBJ(id<MTLComputeCommandEncoder>, enc) setTexture:t atIndex:index];
}

#define M4_WORK (MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure)
void rn_enc_barrier(void *enc, int kind) {
    if (!enc) return;
    if (rn_m4) {
        if (kind != RN_ENC_RENDER)
            [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterEncoderStages:M4_WORK beforeEncoderStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
        return;
    }
    if (kind == RN_ENC_COMPUTE) [RN_OBJ(id<MTLComputeCommandEncoder>, enc) memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
}

// Metal 4: everything committed to the queue before this (compute or blit) encoder has finished, and is visible,
// before the encoder's work starts. Acceleration structure builds and ray traces read what earlier passes wrote
// (skinned vertices, instance buffers, the structures themselves) by GPU address: nothing else orders them.
void rn_enc_after_queue(void *enc) {
    if (!enc || !rn_m4 || getenv("RT_RN_NO_QUEUE_BARRIER")) return;
    [RN_OBJ(id<MTL4ComputeCommandEncoder>, enc) barrierAfterQueueStages:M4_WORK | MTLStageVertex | MTLStageFragment
                                                          beforeStages:M4_WORK visibilityOptions:MTL4VisibilityOptionDevice];
}

// ---------------- deferred release ----------------
// kept two seconds: far longer than any frame in flight
typedef struct { void *obj; uint64_t t, cb; bool resident; } Deferred;   // cb: every command buffer before this one has to be gone
static Deferred *dq; static uint32_t dq_head, dq_n, dq_cap;   // a ring that grows: never released early (a level's
static pthread_mutex_t dq_mu = PTHREAD_MUTEX_INITIALIZER;     // streaming retires thousands of structures a second)
static void defer(void *obj, bool resident) {
    if (!obj) return;
    uint64_t now = rn_now(), next, oldest = live_oldest(&next);
    pthread_mutex_lock(&dq_mu);
    while (dq_n && now - dq[dq_head].t > 2000000000ull && dq[dq_head].cb <= oldest) {
        if (dq[dq_head].resident) rn_resident(dq[dq_head].obj, false);
        CFRelease(dq[dq_head].obj); dq_head = (dq_head + 1) % dq_cap; dq_n--;
    }
    if (dq_n == dq_cap) {
        uint32_t cap = dq_cap ? dq_cap * 2 : 4096; Deferred *n = malloc(cap * sizeof *n);
        for (uint32_t i = 0; i < dq_n; i++) n[i] = dq[(dq_head + i) % dq_cap];
        free(dq); dq = n; dq_cap = cap; dq_head = 0;
        if (cap > 4096) RN_LOG("deferred releases: %u pending\n", dq_n);
    }
    dq[(dq_head + dq_n++) % dq_cap] = (Deferred){obj, now, next, resident};
    pthread_mutex_unlock(&dq_mu);
}
void rn_defer_release(void *obj) { defer(obj, false); }
// a resident allocation: it stays in the residency set until it is released too (in flight work may still use it)
void rn_defer_retire(void *obj) { defer(obj, true); }

// ---------------- waiting for the GPU ----------------
// vkDeviceWaitIdle(device): everything submitted has run. The engine calls it before it frees and reallocates its
// resources (settings changes such as turning ray tracing on); Metal 4 command buffers don't keep what they use alive,
// so returning early let the GPU read freed memory (and hang).
void rn_wait_idle(void) {
    static id<MTLSharedEvent> ev; static uint64_t v;
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu);
    if (!ev) ev = [dev() newSharedEvent];
    rn_queue_signal((__bridge void *)ev, ++v);
    uint64_t t0 = rn_now();
    if (![ev waitUntilSignaledValue:v timeoutMS:5000]) RN_LOG("device wait idle: timed out\n");
    static uint64_t total; total += rn_now() - t0;
    if (v <= 5 || v % 100 == 0) RN_LOG("device wait idle: %llu calls, %.1f ms waited in all\n", (unsigned long long)v, total / 1e6);
    pthread_mutex_unlock(&mu);
}
void I_vulkan_1_dll_vkDeviceWaitIdle(CPU *c) { rn_wait_idle(); RET(VK_SUCCESS); }
