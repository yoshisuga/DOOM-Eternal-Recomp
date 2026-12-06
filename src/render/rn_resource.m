#include <stdatomic.h>
// Memory, buffers, command pools / buffers (as objects), fences and semaphores.
//
// Memory (Apple GPUs: unified memory):
//   RN_MEM_SHARED / RN_MEM_CACHED   one shared MTLBuffer; vkMapMemory hands the engine its contents (guest pointers are
//                                   host pointers), so uploads are the engine's own memcpys, with nothing to flush
//   RN_MEM_PRIVATE                  a placement MTLHeap: buffers and images the engine binds at offsets in one allocation
//                                   are placed at those offsets, so the aliasing its transient targets rely on is real
// A VkBuffer is an MTLBuffer and an offset: the shared allocation's buffer (offset = bind offset), or a buffer placed in
// the heap (offset 0).
//
// Fences and semaphores are MTLSharedEvents. A submission signals value v on its command buffer; a fence is signaled
// when the event reaches the value of its last submission.
#import <Metal/Metal.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

// ---------------- memory ----------------
// the pages bound in each sparse buffer, to find uses of pages never bound
typedef struct { void *mtl; uint64_t pages; uint8_t *bound; } SparseMap;
static SparseMap sparse_maps[8];
int rn_nsparse;
static pthread_mutex_t sparse_mu = PTHREAD_MUTEX_INITIALIZER;
static SparseMap *sparse_map(void *mtl) {
    for (int i = 0; i < 8; i++) if (sparse_maps[i].mtl == mtl) return &sparse_maps[i];
    return NULL;
}
void rn_sparse_check_(void *mtl, uint64_t off, uint64_t size, const char *what) {
    pthread_mutex_lock(&sparse_mu);
    SparseMap *m = mtl ? sparse_map(mtl) : NULL;
    if (m && size && !(off == 0 && size >= m->pages * RN_SPARSE_PAGE)) {   // the whole buffer: the engine indexes into bound pages
        uint64_t p0 = off / RN_SPARSE_PAGE, p1 = MIN((off + size - 1) / RN_SPARSE_PAGE, m->pages - 1), miss = 0, first = 0;
        for (uint64_t p = p0; p <= p1; p++) if (!m->bound[p]) { if (!miss++) first = p; }
        static int said; if (miss && said++ < 200)
            RN_LOG("sparse: %s uses unbound pages of buffer %d: 0x%llx + 0x%llx (%llu of %llu pages unbound, first at 0x%llx)\n", what,
                   (int)(m - sparse_maps), (unsigned long long)off, (unsigned long long)size, (unsigned long long)miss,
                   (unsigned long long)(p1 - p0 + 1), (unsigned long long)(first * RN_SPARSE_PAGE));
    }
    pthread_mutex_unlock(&sparse_mu);
}
// sparse buffers are backed whole (640 MB the engine reserves, of which it binds a few MB). RT_RN_SPARSE=1 (Metal 4):
// placement sparse buffers the engine binds pages into; ray traced surfaces then shade black in places (what the hit
// shaders read from them reads 0), so not yet
// The address the engine gets for a sparse buffer whose Metal buffer is put off (rn_buffer_back): in a range no Metal
// address is in, turned into the real one where it is used (the shader binding table's, at vkCmdTraceRaysKHR).
#define RN_FAKE_BASE (1ull << 62)
static RnBuffer *fakes[16];
uint64_t rn_addr_real(uint64_t a) {
    if (a < RN_FAKE_BASE || a >= RN_FAKE_BASE + (16ull << 40)) return a;
    RnBuffer *b = fakes[(a - RN_FAKE_BASE) >> 40];
    return b && b->mtl ? RN_OBJ(id<MTLBuffer>, b->mtl).gpuAddress + (a & ((1ull << 40) - 1)) : 0;
}
// A sparse buffer the engine binds small pieces into (its 128 MB table, a few MB of it in use): on Metal 4 a placement
// sparse buffer, with a 64 KB page of our own mapped under every range the engine binds. The engine's own memory
// object is not used (it writes the buffer through the buffer, after the bind), so its binds can stay 256-byte
// pieces. Pages stay mapped once they are: what the engine unbinds it binds again, and a page may hold other pieces.
// Unmapped pages read 0 and cost nothing; the buffer's address is real from the start. RT_RN_SPARSE_WHOLE=1: backed
// whole, as on Metal 3.
extern _Atomic int64_t rn_mem_own_buf;
#define OWN_HEAP_PAGES 64u   // pages a heap of ours holds (4 MB)
typedef struct RnOwnSparse { uint8_t *mapped; uint64_t pages, nmapped; void **heaps; uint32_t nheap, heap_used; } RnOwnSparse;
static void own_map(RnBuffer *b, uint64_t off, uint64_t size) {   // the engine bound [off, off + size)
    RnOwnSparse *o = b->own;
    id<MTL4CommandQueue> q = RN_OBJ(id<MTL4CommandQueue>, rn_mtl_queue4());
    if (!o || !size || !q) return;
    id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    uint64_t p0 = off / RN_SPARSE_PAGE, p1 = MIN((off + size - 1) / RN_SPARSE_PAGE, o->pages - 1);
    for (uint64_t p = p0; p <= p1; p++) {
        if (o->mapped[p]) continue;
        if (!o->nheap || o->heap_used == OWN_HEAP_PAGES) {
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate;
            hd.hazardTrackingMode = rn_untracked() ? MTLHazardTrackingModeUntracked : MTLHazardTrackingModeTracked;
            hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
            hd.size = (uint64_t)OWN_HEAP_PAGES * RN_SPARSE_PAGE;
            id<MTLHeap> h = [dev newHeapWithDescriptor:hd];
            if (!h) { static int said; if (said++ < 4) RN_LOG("sparse: no memory for a page heap\n"); return; }
            o->heaps = realloc(o->heaps, (o->nheap + 1) * sizeof *o->heaps);
            o->heaps[o->nheap++] = RN_RETAIN(h); o->heap_used = 0;
            rn_resident(o->heaps[o->nheap - 1], true); rn_resident_commit();
            rn_mem_own_buf += (int64_t)hd.size;
        }
        MTL4UpdateSparseBufferMappingOperation op = { .mode = MTLSparseTextureMappingModeMap, .bufferRange = NSMakeRange(p, 1), .heapOffset = o->heap_used++ };
        [q updateBufferMappings:RN_OBJ(id<MTLBuffer>, b->mtl) heap:RN_OBJ(id<MTLHeap>, o->heaps[o->nheap - 1]) operations:&op count:1];
        o->mapped[p] = 1; o->nmapped++;
        if (o->nmapped == 1 || o->nmapped % 64 == 0) RN_LOG("sparse: the %llu MB buffer has %.1f MB mapped\n", (unsigned long long)(b->size >> 20), o->nmapped * (double)RN_SPARSE_PAGE / 1048576.0);
    }
}
static bool rn_sparse(void) { static int on = -1; if (on < 0) { const char *e = getenv("RT_RN_SPARSE"); on = rn_m4 && e && *e == '1'; } return on; }
static _Atomic uint64_t mem_total;
// memory, for the log (rn_mem_report): the engine's allocations by kind, what is placed in its heaps, our own textures
_Atomic int64_t rn_mem_heap, rn_mem_shared, rn_mem_placed_img, rn_mem_placed_buf, rn_mem_own_tex, rn_mem_own_buf;
// Deferred engine memory (the default on iOS; RT_RN_HEAPS=1 turns it off, RT_RN_DEFER_HEAPS=1 turns it on elsewhere):
// a private memory object is not a Metal heap: every buffer and image the engine binds into it is a Metal resource of
// its own, of its own size, so only what the engine uses is committed (its heaps run a fifth to a third empty). What
// is lost is aliasing: resources the engine overlaps in one memory get memory each (logged, rn_mem_alias).
_Atomic int64_t rn_mem_alias;
bool rn_mem_deferred(void) {
    static int on = -1;
    if (on < 0) {
        const char *h = getenv("RT_RN_HEAPS"), *d = getenv("RT_RN_DEFER_HEAPS");
#if TARGET_OS_IPHONE
        on = !(h && *h == '1');
#else
        on = d && *d == '1';
#endif
        (void)h; (void)d;
    }
    return on;
}
// a resource bound into deferred memory (bytes < 0: unbound)
void rn_mem_bind_bytes(RnMemory *m, int64_t bytes) {
    if (!m || !m->deferred) return;
    long long now = (m->bound += bytes), before = now - bytes;
    int64_t over = (now > (long long)m->size ? now - (long long)m->size : 0) - (before > (long long)m->size ? before - (long long)m->size : 0);
    if (over) {
        int64_t a = rn_mem_alias += over;
        static int lg; if (over > 0 && lg < 16) { lg++; RN_LOG("deferred memory %p (%llu MB): resources bound overlap (aliasing), %.1f MB more committed in all\n",
                                                             (void *)m, (unsigned long long)(m->size >> 20), a / 1048576.0); }
    }
}
void rn_pool_report(void);
void rn_mem_report(void) {
    rn_pool_report();
    RN_LOG("memory: engine heaps %.0f MB%s (images placed in them %.0f MB, buffers %.0f MB, aliased %.0f MB), engine shared %.0f MB, "
           "textures of our own %.0f MB, buffers of our own %.0f MB\n", rn_mem_heap / 1048576.0, rn_mem_deferred() ? " deferred" : "",
           rn_mem_placed_img / 1048576.0, rn_mem_placed_buf / 1048576.0, rn_mem_alias / 1048576.0,
           rn_mem_shared / 1048576.0, rn_mem_own_tex / 1048576.0, rn_mem_own_buf / 1048576.0);
}

// vkAllocateMemory(device, VkMemoryAllocateInfo*, alloc, *memory)
void I_vulkan_1_dll_vkAllocateMemory(CPU *c) {
    const VkMemoryAllocateInfo *ai = PTR(A1);
    id<MTLDevice> d = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
    RnMemory *m = calloc(1, sizeof *m);
    m->size = ai->allocationSize; m->type = ai->memoryTypeIndex;
    if (m->type == RN_MEM_PRIVATE && rn_mem_deferred() && !rn_sparse()) {
        m->deferred = true;   // (nothing made: each resource bound into it is)
    } else if (m->type == RN_MEM_PRIVATE) {
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.storageMode = MTLStorageModePrivate;
        hd.hazardTrackingMode = rn_untracked() ? MTLHazardTrackingModeUntracked : MTLHazardTrackingModeTracked;
        hd.size = ai->allocationSize;
        if (rn_sparse()) hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;   // its pages may back a sparse buffer
        uint64_t t0_rn_cost_heap = rn_now();
    id<MTLHeap> h = [d newHeapWithDescriptor:hd];
    rn_cost(RN_COST_HEAP, t0_rn_cost_heap);
        if (!h) { free(m); RN_LOG("vkAllocateMemory: no heap of %llu bytes\n", (unsigned long long)ai->allocationSize); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        m->heap = RN_RETAIN(h);
        rn_resident(m->heap, true);
    } else {
        id<MTLBuffer> b = [d newBufferWithLength:ai->allocationSize
                                         options:MTLResourceStorageModeShared |
                                                 (m->type == RN_MEM_SHARED ? MTLResourceCPUCacheModeWriteCombined : 0) |
                                                 (rn_untracked() ? MTLResourceHazardTrackingModeUntracked : 0)];
        if (!b) { free(m); RN_LOG("vkAllocateMemory: no buffer of %llu bytes\n", (unsigned long long)ai->allocationSize); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        m->buffer = RN_RETAIN(b); m->map = b.contents;
        rn_resident(m->buffer, true);
    }
    uint64_t t = mem_total += ai->allocationSize;
    if (m->heap || m->deferred) rn_mem_heap += ai->allocationSize; else rn_mem_shared += ai->allocationSize;
    if (ai->allocationSize >= (16u << 20)) RN_LOG("big memory: type %u, %.1f MB (engine total %.0f MB)\n", m->type, ai->allocationSize / 1048576.0, t / 1048576.0);
    RN_TRACE("vkAllocateMemory: type %u, %llu bytes (total %.1f MiB)\n", m->type, (unsigned long long)ai->allocationSize, t / 1048576.0);
    *(uint64_t *)PTR(A3) = RN_TOKEN(m);
    RET(VK_SUCCESS);
}
// vkFreeMemory(device, memory, alloc)
void I_vulkan_1_dll_vkFreeMemory(CPU *c) {
    RnMemory *m = PTR(A1);
    if (!m) return;
    mem_total -= m->size;
    if (m->heap || m->deferred) rn_mem_heap -= m->size; else rn_mem_shared -= m->size;
    { extern void rn_bda_forget(void *); rn_bda_forget(m->buffer); }   // (its device addresses name nothing from here)
    if (rn_m4) { rn_defer_retire(m->buffer); rn_defer_retire(m->heap); }   // Metal 4 command buffers don't keep them alive
    else { rn_resident(m->buffer, false); rn_resident(m->heap, false); RN_RELEASE(m->buffer); RN_RELEASE(m->heap); }
    free(m);
}
// vkMapMemory(device, memory, offset, size, flags, **data)
void I_vulkan_1_dll_vkMapMemory(CPU *c) {
    RnMemory *m = PTR(A1);
    if (!m || !m->map) { RET(VK_ERROR_MEMORY_MAP_FAILED); return; }
    *(uint64_t *)PTR(AN(5)) = (uint64_t)(uintptr_t)m->map + A2;
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkUnmapMemory(CPU *c) { }

// ---------------- buffers ----------------
// vkCreateBuffer(device, VkBufferCreateInfo*, alloc, *buffer)
void I_vulkan_1_dll_vkCreateBuffer(CPU *c) {
    const VkBufferCreateInfo *ci = PTR(A1);
    RnBuffer *b = calloc(1, sizeof *b);
    b->size = ci->size; b->usage = ci->usage;
    if ((ci->flags & VK_BUFFER_CREATE_SPARSE_BINDING_BIT) && !getenv("RT_RN_NO_SPARSE")) {
        // sparse (the engine's ray tracing shader binding table and the like: hundreds of MB of address space it
        // binds pages into with vkQueueBindSparse): backed whole, so its address and contents are real. Opt-in
        // (RT_RN_SPARSE=1, Metal 4): a placement sparse buffer with only the engine's binds mapped. Not the default:
        // with ray tracing on the GPU hangs (it reads pages the logged binds never mapped; to be understood).
        id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        MTLResourceOptions o = MTLResourceStorageModePrivate | (rn_untracked() ? MTLResourceHazardTrackingModeUntracked : 0);
        id<MTLBuffer> mb = nil;
        if (rn_sparse()) {
            mb = [dev newBufferWithLength:(ci->size + RN_SPARSE_PAGE - 1) & ~(uint64_t)(RN_SPARSE_PAGE - 1) options:o placementSparsePageSize:MTLSparsePageSize64];
            b->sparse = mb != nil;
            if (mb) {
                pthread_mutex_lock(&sparse_mu);
                SparseMap *m = sparse_map(NULL);
                if (m) { m->mtl = (__bridge void *)mb; m->pages = mb.length / RN_SPARSE_PAGE; m->bound = calloc(m->pages, 1); rn_nsparse++;
                         RN_LOG("sparse: buffer %d is %llu MB at gpu 0x%llx\n", (int)(m - sparse_maps), (unsigned long long)(mb.length >> 20), (unsigned long long)mb.gpuAddress); }
                pthread_mutex_unlock(&sparse_mu);
            }
        }
        // Backed whole, a buffer costs its whole size once it is resident, bound or not: it becomes resident with
        // the engine's first bind into it (rn_buffer_back). The shader binding table (512 MB, made with ray tracing
        // off too and then never bound into) is only read through its address and written after a bind: its Metal
        // buffer is not even made before one of those.
        bool later = !mb && (ci->usage & VK_BUFFER_USAGE_SHADER_BINDING_TABLE_BIT_KHR);
        if (!mb && !later && rn_m4 && rn_mtl_queue4() && !getenv("RT_RN_SPARSE_WHOLE")) {   // pages of our own under the engine's binds
            mb = [dev newBufferWithLength:(ci->size + RN_SPARSE_PAGE - 1) & ~(uint64_t)(RN_SPARSE_PAGE - 1) options:o placementSparsePageSize:MTLSparsePageSize64];
            if (mb) {
                RnOwnSparse *os = calloc(1, sizeof *os);
                os->pages = mb.length / RN_SPARSE_PAGE; os->mapped = calloc(os->pages, 1);
                b->own = os; b->mtl = RN_RETAIN(mb); rn_resident(b->mtl, true);
                RN_LOG("vkCreateBuffer: sparse buffer of %llu MB, pages mapped where the engine binds (usage 0x%x)\n", (unsigned long long)(ci->size >> 20), ci->usage);
                *(uint64_t *)PTR(A3) = RN_TOKEN(b);
                RET(VK_SUCCESS);
                return;
            }
        }
        if (!mb && !later) mb = [dev newBufferWithLength:ci->size options:o];
        if (mb) { b->mtl = RN_RETAIN(mb); if (b->sparse) rn_resident(b->mtl, true); else b->unres = true; }
        if (later) {   // (the engine asks for its address at once: one of our own until there is a buffer)
            b->unres = true;
            pthread_mutex_lock(&sparse_mu);
            for (int i = 0; i < 16; i++) if (!fakes[i]) { fakes[i] = b; b->fake = RN_FAKE_BASE + ((uint64_t)i << 40); break; }
            pthread_mutex_unlock(&sparse_mu);
            if (!b->fake) { later = false; mb = [dev newBufferWithLength:ci->size options:o]; if (mb) b->mtl = RN_RETAIN(mb); }
        }
        RN_LOG("vkCreateBuffer: sparse buffer of %llu MB %s (usage 0x%x)\n", (unsigned long long)(ci->size >> 20),
               later ? "made when the engine first uses it" : !mb ? "- FAILED" : b->sparse ? "(pages bound by the engine)" : "backed whole", ci->usage);
    }
    *(uint64_t *)PTR(A3) = RN_TOKEN(b);
    RET(VK_SUCCESS);
}
void rn_bda_forget(void *mtl);
void I_vulkan_1_dll_vkDestroyBuffer(CPU *c) { RnBuffer *b = PTR(A1);
    if (b && b->fake) { pthread_mutex_lock(&sparse_mu); fakes[(b->fake - RN_FAKE_BASE) >> 40] = NULL; pthread_mutex_unlock(&sparse_mu); }
    if (b && b->mem && (b->mem->heap || b->mem->deferred) && b->mtl) rn_mem_placed_buf -= b->size;
    if (b && b->mem && b->mem->deferred && b->mtl) {   // (a buffer of its own: resident while it lives)
        rn_mem_bind_bytes(b->mem, -(int64_t)b->size);
        rn_bda_forget(b->mtl); if (rn_m4) rn_defer_retire(b->mtl); else { rn_resident(b->mtl, false); RN_RELEASE(b->mtl); }
        b->mtl = NULL;
    }
    if (b && b->own) {   // (its pages go with it)
        RnOwnSparse *o = b->own;
        for (uint32_t i = 0; i < o->nheap; i++) { rn_mem_own_buf -= (int64_t)OWN_HEAP_PAGES * RN_SPARSE_PAGE; if (rn_m4) rn_defer_retire(o->heaps[i]); else RN_RELEASE(o->heaps[i]); }
        free(o->heaps); free(o->mapped); free(o); b->own = NULL;
    } else
    if (b && !b->mem && b->mtl && !b->sparse && !b->unres) rn_mem_own_buf -= RN_OBJ(id<MTLBuffer>, b->mtl).length;
    if (b && !b->mem && b->mtl && b->unres) { rn_bda_forget(b->mtl); if (rn_m4) rn_defer_release(b->mtl); else RN_RELEASE(b->mtl); b->mtl = NULL; }   // (never resident)
    if (b && b->sparse) { pthread_mutex_lock(&sparse_mu); SparseMap *m = sparse_map(b->mtl); if (m) { free(m->bound); *m = (SparseMap){0}; rn_nsparse--; } pthread_mutex_unlock(&sparse_mu); }
    if (b) { if (!b->mem && b->mtl) { rn_bda_forget(b->mtl); if (rn_m4) rn_defer_retire(b->mtl); else { rn_resident(b->mtl, false); RN_RELEASE(b->mtl); } b->mtl = NULL; } if (b->mem && b->mem->heap) rn_bda_forget(b->mtl); if (b->mem && b->mem->heap) { rn_defer_release(b->mtl); b->mtl = NULL; } else b->mtl = NULL; free(b); } }
// vkGetBufferMemoryRequirements(device, buffer, VkMemoryRequirements*): any memory type; 256-byte alignment covers
// constant, storage and texel buffer offsets on Apple GPUs
void I_vulkan_1_dll_vkGetBufferMemoryRequirements(CPU *c) {
    RnBuffer *b = PTR(A1);
    VkMemoryRequirements *r = PTR(A2);
    r->size = (b->size + 255) & ~255ull;
    r->alignment = 256;
    r->memoryTypeBits = (1u << RN_MEM_TYPES) - 1;
    if (b->sparse) {   // bound in whole pages, from heaps
        r->size = (b->size + RN_SPARSE_PAGE - 1) & ~(uint64_t)(RN_SPARSE_PAGE - 1);
        r->alignment = RN_SPARSE_PAGE; r->memoryTypeBits = 1u << RN_MEM_PRIVATE;
    }
}
// vkBindBufferMemory(device, buffer, memory, offset)
void I_vulkan_1_dll_vkBindBufferMemory(CPU *c) {
    RnBuffer *b = PTR(A1); RnMemory *m = PTR(A2); VkDeviceSize off = A3;
    b->mem = m;
    if (m->deferred) {
        id<MTLBuffer> mb = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:b->size options:MTLResourceStorageModePrivate |
                                                                       (rn_untracked() ? MTLResourceHazardTrackingModeUntracked : 0)];
        if (!mb) { RN_LOG("vkBindBufferMemory: no buffer of %llu bytes\n", (unsigned long long)b->size); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        b->mtl = RN_RETAIN(mb); b->offset = 0; b->heap_off = off; rn_mem_placed_buf += b->size;
        rn_resident(b->mtl, true); rn_mem_bind_bytes(m, (int64_t)b->size);
        if (b->size >= (8u << 20)) RN_LOG("big buffer: %.1f MB, usage 0x%x, memory %p (%llu MB) at %llu\n", b->size / 1048576.0, b->usage, (void *)m, (unsigned long long)(m->size >> 20), (unsigned long long)off);
    } else if (m->heap) {
        id<MTLBuffer> mb = [RN_OBJ(id<MTLHeap>, m->heap) newBufferWithLength:b->size options:MTLResourceStorageModePrivate offset:off];
        if (!mb) { RN_LOG("vkBindBufferMemory: placing %llu bytes at %llu failed\n", (unsigned long long)b->size, (unsigned long long)off); RET(VK_ERROR_OUT_OF_DEVICE_MEMORY); return; }
        b->mtl = RN_RETAIN(mb); b->offset = 0; b->heap_off = off; rn_mem_placed_buf += b->size;
    } else {
        b->mtl = m->buffer; b->offset = off;   // borrowed: the memory owns it
    }
    RET(VK_SUCCESS);
}

// a sparse buffer backed whole is in use (the engine's first bind into it, or its address asked for): made if it was
// put off, and resident from here on
void rn_buffer_back(RnBuffer *b) {
    if (!b || !b->unres) return;
    pthread_mutex_lock(&sparse_mu);
    if (b->unres) {
        if (!b->mtl) {
            id<MTLBuffer> mb = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newBufferWithLength:b->size options:MTLResourceStorageModePrivate | (rn_untracked() ? MTLResourceHazardTrackingModeUntracked : 0)];
            if (mb) b->mtl = RN_RETAIN(mb);
        }
        if (b->mtl) {
            b->unres = false; rn_resident(b->mtl, true); rn_resident_commit(); rn_mem_own_buf += RN_OBJ(id<MTLBuffer>, b->mtl).length;
            RN_LOG("sparse(whole): the %llu MB buffer is in use: resident now\n", (unsigned long long)(b->size >> 20));
        } else RN_LOG("sparse(whole): no memory for the %llu MB buffer\n", (unsigned long long)(b->size >> 20));
    }
    pthread_mutex_unlock(&sparse_mu);
}

// vkQueueBindSparse(queue, count, VkBindSparseInfo*, fence): buffer page binds become mapping updates on the Metal 4
// queue (in order with the command buffers committed so far). One queue: the semaphores need nothing.
void I_vulkan_1_dll_vkQueueBindSparse(CPU *c) {
    uint32_t n = (uint32_t)A1; const VkBindSparseInfo *bi = PTR(A2); RnSync *f = PTR(A3);
    id<MTL4CommandQueue> q = RN_OBJ(id<MTL4CommandQueue>, rn_mtl_queue4());
    static uint64_t mapped; static int said;
    for (uint32_t i = 0; i < n; i++) {
        const VkSparseBufferMemoryBindInfo *bb = PTR((uint64_t)(uintptr_t)bi[i].pBufferBinds);
        for (uint32_t j = 0; j < bi[i].bufferBindCount; j++) {
            RnBuffer *b = PTR((uint64_t)bb[j].buffer);
            const VkSparseMemoryBind *mb = PTR((uint64_t)(uintptr_t)bb[j].pBinds);
            for (uint32_t k = 0; k < bb[j].bindCount; k++) {
                RnMemory *m = PTR((uint64_t)mb[k].memory);
                if (b && !b->sparse && m) rn_buffer_back(b);
                if (b && b->own && m) { pthread_mutex_lock(&sparse_mu); own_map(b, mb[k].resourceOffset, mb[k].size); pthread_mutex_unlock(&sparse_mu); }
                if (b && !b->sparse) {   // debugging: what the engine binds into a sparse buffer we back whole
                    static struct { void *b, *m; uint64_t r, mo, sz; } live[4096]; static uint32_t nl; static uint64_t nb, nun, nmoved, nrebound, nshared, bytes; static int lg;
                    uint64_t r = mb[k].resourceOffset, sz = mb[k].size, mo = mb[k].memoryOffset;
                    pthread_mutex_lock(&sparse_mu);
                    bool moved = false, rebound = false;
                    for (uint32_t t = 0; t < nl;) {
                        bool same_range = live[t].b == b && live[t].r < r + sz && r < live[t].r + live[t].sz;
                        bool same_mem = m && live[t].m == m && live[t].mo < mo + sz && mo < live[t].mo + live[t].sz;
                        if (same_mem && !(live[t].b == b && live[t].r - live[t].mo == r - mo)) moved = true;   // that memory was mapped elsewhere
                        if (same_range) { if (m && live[t].m && (live[t].m != m || live[t].r - live[t].mo != r - mo)) rebound = true; live[t] = live[--nl]; } else t++;
                    }
                    if (m) { if (nl < 4096) live[nl++] = (typeof(live[0])){b, m, r, mo, sz}; nb++; bytes += sz; nshared += !m->heap; } else nun++;
                    nmoved += moved; nrebound += rebound;
                    if (lg < 24 && (moved || rebound || !m || (m && !m->heap) || lg < 6)) { lg++;
                        RN_LOG("sparse(whole): buffer %p (%llu MB) %s 0x%llx + 0x%llx <- memory %p (%s, %llu MB) at 0x%llx%s%s\n", (void *)b, (unsigned long long)(b->size >> 20), m ? "bind" : "unbind",
                               (unsigned long long)r, (unsigned long long)sz, (void *)m, !m ? "-" : m->heap ? "heap" : "shared/mapped", m ? (unsigned long long)(m->size >> 20) : 0, (unsigned long long)mo,
                               moved ? " MOVED (memory was mapped elsewhere)" : "", rebound ? " REBOUND (range had other memory)" : ""); }
                    if ((nb + nun) % 500 == 0) RN_LOG("sparse(whole): %llu binds (%.1f MB, %llu of shared/mapped memory), %llu unbinds, %llu moved, %llu rebound; %u ranges live\n",
                        (unsigned long long)nb, bytes / 1048576.0, (unsigned long long)nshared, (unsigned long long)nun, (unsigned long long)nmoved, (unsigned long long)nrebound, nl);
                    pthread_mutex_unlock(&sparse_mu);
                }
                if (!b || !b->sparse || !q) continue;   // backed whole: nothing to do
                uint64_t r = mb[k].resourceOffset, sz = mb[k].size, mo = mb[k].memoryOffset;
                if (r % RN_SPARSE_PAGE || mo % RN_SPARSE_PAGE || (m && !m->heap)) {
                    if (said++ < 20) RN_LOG("vkQueueBindSparse: bind at 0x%llx (memory 0x%llx, type %u) not page aligned or not a heap: skipped\n",
                                            (unsigned long long)r, (unsigned long long)mo, m ? m->type : 99);
                    continue;
                }
                MTL4UpdateSparseBufferMappingOperation op = {
                    .mode = m ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap,
                    .bufferRange = NSMakeRange(r / RN_SPARSE_PAGE, (sz + RN_SPARSE_PAGE - 1) / RN_SPARSE_PAGE),
                    .heapOffset = m ? mo / RN_SPARSE_PAGE : 0,
                };
                [q updateBufferMappings:RN_OBJ(id<MTLBuffer>, b->mtl) heap:m ? RN_OBJ(id<MTLHeap>, m->heap) : nil operations:&op count:1];
                pthread_mutex_lock(&sparse_mu);
                SparseMap *sm = sparse_map(b->mtl);
                for (NSUInteger p = op.bufferRange.location; sm && p < op.bufferRange.location + op.bufferRange.length && p < sm->pages; p++) sm->bound[p] = m != NULL;
                static int bl; if (bl++ < 16) RN_LOG("sparse: buffer %d %s 0x%llx + 0x%llx (memory %p at 0x%llx, %llu MB)\n", sm ? (int)(sm - sparse_maps) : -1, m ? "bind" : "unbind",
                       (unsigned long long)r, (unsigned long long)sz, (void *)m, (unsigned long long)mo, m ? (unsigned long long)(m->size >> 20) : 0);
                pthread_mutex_unlock(&sparse_mu);
                if (m) mapped += sz; else mapped -= MIN(mapped, sz);
            }
        }
        if (bi[i].imageOpaqueBindCount || bi[i].imageBindCount) { static int si; if (!si++) RN_LOG("vkQueueBindSparse: image binds ignored\n"); }
    }
    static int logs; if (logs++ < 8) RN_LOG("vkQueueBindSparse: %u infos, %.1f MB mapped into sparse buffers\n", n, mapped / 1048576.0);
    if (f) { uint64_t v = ++f->next; rn_queue_signal(f->event, v); f->target = v; }
    RET(VK_SUCCESS);
}

// ---------------- command pools and buffers ----------------
// The engine allocates its command buffers once and re-records them (no free, no pool reset). Recording into Metal
// is the next milestone; for now they are objects the engine can hold.
void I_vulkan_1_dll_vkCreateCommandPool(CPU *c) {
    const VkCommandPoolCreateInfo *ci = PTR(A1);
    RnCmdPool *p = calloc(1, sizeof *p); p->family = ci->queueFamilyIndex;
    *(uint64_t *)PTR(A3) = RN_TOKEN(p);
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkDestroyCommandPool(CPU *c) { free(PTR(A1)); }
// vkAllocateCommandBuffers(device, VkCommandBufferAllocateInfo*, VkCommandBuffer*)
void I_vulkan_1_dll_vkAllocateCommandBuffers(CPU *c) {
    const VkCommandBufferAllocateInfo *ai = PTR(A1);
    uint64_t *out = PTR(A2);
    for (uint32_t i = 0; i < ai->commandBufferCount; i++) {
        RnCmd *cb = calloc(1, sizeof *cb);
        cb->pool = (RnCmdPool *)(uintptr_t)ai->commandPool; cb->level = ai->level;
        out[i] = RN_TOKEN(cb);
    }
    RET(VK_SUCCESS);
}

// ---------------- fences and semaphores ----------------
static RnSync *sync_new(bool fence, bool signaled) {
    RnSync *s = calloc(1, sizeof *s);
    s->event = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSharedEvent]);
    s->fence = fence;
    s->target = signaled ? 0 : UINT64_MAX;
    return s;
}
void I_vulkan_1_dll_vkCreateFence(CPU *c) {
    const VkFenceCreateInfo *ci = PTR(A1);
    *(uint64_t *)PTR(A3) = RN_TOKEN(sync_new(true, ci->flags & VK_FENCE_CREATE_SIGNALED_BIT));
    RET(VK_SUCCESS);
}
void I_vulkan_1_dll_vkCreateSemaphore(CPU *c) { *(uint64_t *)PTR(A3) = RN_TOKEN(sync_new(false, false)); RET(VK_SUCCESS); }
static void sync_free(RnSync *s) { if (s) { RN_RELEASE(s->event); free(s); } }
void I_vulkan_1_dll_vkDestroyFence(CPU *c) { sync_free(PTR(A1)); }
void I_vulkan_1_dll_vkDestroySemaphore(CPU *c) { sync_free(PTR(A1)); }

static bool fence_done(RnSync *f) {
    uint64_t t = f->target;
    if (t == UINT64_MAX) {
        // reset and never submitted: only possible while vkQueueSubmit is still a trap. Treated as signaled so the
        // engine's frame loop can run on; logged once.
        static int said;
        if (!said++) RN_LOG("fence waited on with no submission behind it (vkQueueSubmit not rewritten yet): treated as signaled\n");
        return true;
    }
    return RN_OBJ(id<MTLSharedEvent>, f->event).signaledValue >= t;
}
// vkGetFenceStatus(device, fence)
void I_vulkan_1_dll_vkGetFenceStatus(CPU *c) { RET(fence_done(PTR(A1)) ? VK_SUCCESS : VK_NOT_READY); }
// vkResetFences(device, count, fences)
void I_vulkan_1_dll_vkResetFences(CPU *c) {
    const uint64_t *fs = PTR(A2);
    for (uint32_t i = 0; i < (uint32_t)A1; i++) ((RnSync *)(uintptr_t)fs[i])->target = UINT64_MAX;
    RET(VK_SUCCESS);
}
// vkWaitForFences(device, count, fences, waitAll, timeout ns)
void I_vulkan_1_dll_vkWaitForFences(CPU *c) {
    uint32_t n = (uint32_t)A1; const uint64_t *fs = PTR(A2); bool all = (uint32_t)A3; uint64_t timeout = AN(4);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (;;) {
        uint32_t done = 0;
        for (uint32_t i = 0; i < n; i++) done += fence_done((RnSync *)(uintptr_t)fs[i]);
        if (all ? done == n : done > 0) {
            // debugging: how long the engine blocks on the GPU (per wait, logged every 600 waits)
            static _Atomic uint64_t w_ns, w_max, w_n, w_blocked;
            uint64_t d = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
            w_ns += d; if (d > 100000) w_blocked++;
            uint64_t m = w_max; while (d > m && !atomic_compare_exchange_weak(&w_max, &m, d)) {}
            if (++w_n % 600 == 0) {
                RN_LOG("vkWaitForFences: %.2f ms avg, %.1f max, %llu of 600 blocked\n", w_ns / 600 / 1e6, w_max / 1e6,
                       (unsigned long long)w_blocked);
                w_ns = 0; w_max = 0; w_blocked = 0;
            }
            RET(VK_SUCCESS); return;
        }
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - start >= timeout) { RET(VK_TIMEOUT); return; }
        // block on the first unsignaled fence's event, in short slices so waitAll / timeouts stay exact
        for (uint32_t i = 0; i < n; i++) {
            RnSync *f = (RnSync *)(uintptr_t)fs[i];
            if (!fence_done(f)) {
                uint64_t left_ms = (timeout - (now - start)) / 1000000;
                [RN_OBJ(id<MTLSharedEvent>, f->event) waitUntilSignaledValue:f->target timeoutMS:left_ms < 2 ? left_ms : 2];
                break;
            }
        }
    }
}
