// id Tech 7's frame on Metal (RE1 style: the engine's own functions and call sites):
//
//   swap chain   idSwapChain::Recreate 141d098b0, AcquireBackbuffer 141d09280, Present 141d09670 (natives): the
//                engine's swap chain images are idImages over the renderer's textures; Present copies the current
//                one into the window's CAMetalLayer drawable (the place for MetalFX upscaling later).
//   recording    each engine command buffer (a render context segment) is a Metal command buffer from the moment
//                the engine opens it (frame begin 141c34fe0, new segment 141c345e0) until it closes it (frame end
//                141c32860): call-site patches in tools/patches.txt.
//   submission   frame end closes contexts and segments in exactly the order the engine's submit (141c3a080) hands
//                them to the GPU, so a command buffer is committed when it is closed; the submit call sites only
//                fence the work committed so far (the engine's frame fence).
#import <Metal/Metal.h>
#import <TargetConditionals.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#else
#import <UIKit/UIKit.h>
#endif
#import <QuartzCore/CAMetalLayer.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "rn.h"

// The ray tracing setting across runs. The profile load (idGameSettings::SetCVarsFromFields) doesn't keep
// r_useRayTracing reliably, so the player's choice is kept in ~/Library/Application Support/DOOMEternal-recomp/raytracing
// and set again through the engine's cvar setter once the profile has loaded. The choice is the cvar's value as it
// changes afterwards (the menu applies it without printing anything; the "Modified CVars" list at a map load only
// names cvars off their defaults, so it can't tell a change back to off).
static int rt_apply_saved;
static const char *rt_choice_path(void) {
    static char p[1024];
    if (!p[0]) { snprintf(p, sizeof p, "%s/Library/Application Support/DOOMEternal-recomp", getenv("HOME")); mkdir(p, 0755);
                 strlcat(p, "/raytracing", sizeof p); }
    return p;
}
static int rt_saved_choice(void) {
    FILE *f = fopen(rt_choice_path(), "r"); if (!f) return -1;
    int v = fgetc(f); fclose(f);
    return v == '1' ? 1 : v == '0' ? 0 : -1;
}
void rt_debug_line(const char *s) {
    const char *k = "Cvar 'r_useRayTracing' was modified to '";
    const char *m = strstr(s, k);
    // test runs that force ray tracing on (RT_RN_RT_FORCE / RT_RN_RT_OPAQUE) don't change the player's saved choice
    if (m && (getenv("RT_RN_RT_FORCE") || getenv("RT_RN_RT_OPAQUE"))) return;
    (void)m;
    if (strstr(s, "idGameSettings::SetCVarsFromFields()")) __atomic_store_n(&rt_apply_saved, 1, __ATOMIC_RELEASE);
}
#include "rn_objects.h"
#include "rn_engine.h"
#include "rn_mtl.h"

void *rt_window_metal_layer(uint64_t hwnd);   // framework window.c: the HWND's CAMetalLayer

static _Atomic uint64_t n_open, n_close, n_submit, n_present, n_acquire;
#define COUNT(x) do { uint64_t v_ = ++x; if (rn_trace && (v_ < 4 || v_ % 200 == 0)) \
    RN_LOG("frame: %s %llu (open %llu close %llu submit %llu acquire %llu present %llu)\n", #x, v_, n_open, n_close, \
           n_submit, n_acquire, n_present); } while (0)

// ---------------- recording ----------------
static void end_encoder(RnCmd *cmd) { rn_enc_end(cmd); }
// the engine opens a command buffer (patched vkBeginCommandBuffer sites)
void rn_cmd_open(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (!cmd) return;
    if (cmd->mtl) {   // reopened without being closed: drop what it had
        end_encoder(cmd);
        rn_cb_drop(cmd->mtl); cmd->mtl = NULL;
        free(cmd->span); cmd->span = NULL;   // never committed: no handler will touch it
    }
    rn_resident_commit();
    void *cb = rn_cb_new();
    RnGpuSpan *span = cmd->span = calloc(1, sizeof *span);
    rn_cb_done(cb, ^(double s0, double e0, NSError *err) {   // first handler: runs before the timestamps' (rn_query.m)
        if (err) {   // a GPU fault or timeout: say what it was
            static _Atomic int said; if (said++ < 10) RN_LOG("GPU error: %s (%s %ld) %s\n", err.localizedDescription.UTF8String, err.domain.UTF8String, (long)err.code,
                                                           err.userInfo.description.UTF8String);
        }
        // the busy clock advances by the part of [start, end] not already covered (command buffers can overlap)
        static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; static double covered; static uint64_t busy;
        pthread_mutex_lock(&mu);
        double from = s0 > covered ? s0 : covered;
        uint64_t add = e0 > from ? (uint64_t)((e0 - from) * 1e9) : 0;
        span->start = busy; busy += add; span->end = busy;
        if (e0 > covered) covered = e0;
        pthread_mutex_unlock(&mu);
    });
    cmd->mtl = cb;
    COUNT(n_open);
}
// the engine's pipeline barrier (its batched barrier flush 141c37550, transitions, the streamer's staging copies):
// Metal's hazard tracking is off for the engine's resources, and encoders already run in order (the order fence),
// so what's left is inside one encoder: a memory barrier between compute dispatches, a new encoder for blits.
// Render passes are ended by the engine before its barriers.
void rn_cmd_barrier(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (!cmd || !cmd->enc || !rn_untracked()) return;
    if (cmd->enc_kind == RN_ENC_COMPUTE || (rn_m4 && cmd->enc_kind == RN_ENC_BLIT)) rn_enc_barrier(cmd->enc, cmd->enc_kind);
    else if (cmd->enc_kind == RN_ENC_BLIT) rn_enc_end(cmd);
}
void I_vulkan_1_dll_vkCmdPipelineBarrier(CPU *c) { rn_cmd_barrier(A0); }
// a render pass the engine ends outside its pass functions (frame end, new segment)
void rn_cmd_end_pass(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (cmd && cmd->enc_kind == RN_ENC_RENDER) end_encoder(cmd);
}
// the engine closes a command buffer: held (per thread, in close order = submission order) until the engine submits,
// as Vulkan runs nothing before vkQueueSubmit; the engine may still write the frame's data between the two.
#define PENDING_MAX 256
static __thread void *pending[PENDING_MAX];
static __thread uint32_t npending;
static void commit_pending(void) {
    for (uint32_t i = 0; i < npending; i++) { rn_cb_commit(pending[i]); pending[i] = NULL; }
    npending = 0;
}
void rn_cmd_close(uint64_t token) {
    RnCmd *cmd = PTR(token);
    if (!cmd || !cmd->mtl) return;
    end_encoder(cmd);
    if (npending == PENDING_MAX) commit_pending();
    RnGpuSpan *span = cmd->span; cmd->span = NULL;
    if (span) rn_cb_done(cmd->mtl, ^(double s0, double e0, NSError *err) { free(span); });   // after the timestamps'
    pending[npending++] = cmd->mtl;   // the reference moves to the pending list
    cmd->mtl = NULL;
    if (rn_dbg_capturing()) RN_LOG("dump:   close cmd %p (pending %u)\n", (void *)cmd, npending);
    COUNT(n_close);
}

// ---------------- latency ----------------
// The engine only waits on its frame fence a few frames back, so the CPU could queue several frames ahead of the GPU:
// every queued frame is a frame of input lag. RT_RN_MAX_FRAMES (default 1): at most that many frames in flight
// behind the one just submitted; 0 = no limit (the engine's own).
static double last_submit;   // CACurrentMediaTime of the latest frame submit
_Atomic uint64_t rn_cost_ns[RN_COST_N], rn_cost_cnt[RN_COST_N];
// Hitch log (at present, once a frame): a frame that came over 33 ms after the previous one, with the Metal object creation during it
static uint64_t nd_wait_frame;   // the last nextDrawable wait (rn_swap_present)
static void hitch_check(void) {
    static uint64_t prev; static uint32_t frames, hitches;
    uint64_t now = rn_now(), dt = prev ? now - prev : 0; prev = now;
    uint64_t ns[RN_COST_N], cnt[RN_COST_N];
    for (int k = 0; k < RN_COST_N; k++) { ns[k] = atomic_exchange(&rn_cost_ns[k], 0); cnt[k] = atomic_exchange(&rn_cost_cnt[k], 0); }
    frames++;
    if (dt > 33000000ull && hitches++ < 2000)
        RN_LOG("hitch: %.1f ms at frame %u (drawable wait %.1f ms) | pipelines %llu (%.1f ms), compute %llu (%.1f ms), textures %llu (%.1f ms), heaps %llu (%.1f ms)\n",
               dt / 1e6, frames, nd_wait_frame / 1e6, cnt[0], ns[0] / 1e6, cnt[1], ns[1] / 1e6, cnt[2], ns[2] / 1e6, cnt[3], ns[3] / 1e6);
}
static void frame_submitted(RnSync *f, uint64_t v) {
    rn_ring_mark(f->event, v);
    static int max = -1;
    if (max < 0) { const char *e = getenv("RT_RN_MAX_FRAMES"); max = e ? atoi(e) : 1; RN_LOG("frames in flight: at most %d\n", max); }
    static uint32_t polls;
    if (++polls % 120 == 0) {   // debugging: ~/Library/Caches/DOOMEternal-recomp/maxframes overrides it live
        static char path[512];
        if (!path[0]) snprintf(path, sizeof path, "%s/Library/Caches/DOOMEternal-recomp/maxframes", getenv("HOME") ? getenv("HOME") : "/tmp");
        FILE *fp = fopen(path, "r"); int m;
        if (fp) { if (fscanf(fp, "%d", &m) == 1 && m != max) { max = m; RN_LOG("frames in flight: at most %d (live)\n", max); } fclose(fp); }
    }
    id<MTLSharedEvent> ev = RN_OBJ(id<MTLSharedEvent>, f->event);
    static double inflight_sum; static uint32_t n;
    inflight_sum += (double)(v - MIN(ev.signaledValue, v));
    if (max > 0 && v > (uint64_t)max) {
        uint64_t t0 = rn_now();
        [ev waitUntilSignaledValue:v - max timeoutMS:100];
        static uint64_t sum, mx; static uint32_t n; uint64_t w = rn_now() - t0;
        sum += w; if (w > mx) mx = w;
        if (++n % 600 == 0) { RN_LOG("frames-in-flight wait: %.2f ms avg, %.1f max\n", sum / 600 / 1e6, mx / 1e6); sum = mx = 0; }
    }
    last_submit = CACurrentMediaTime();
    static double t600;
    if (++n % 600 == 0) {
        RN_LOG("frames in flight at submit: %.2f avg, %.1f fps\n", inflight_sum / 600, t600 ? 600 / (last_submit - t600) : 0.0);
        inflight_sum = 0; t600 = last_submit;
    }
}

// ---------------- submission ----------------
// the engine's submit sites (141c3a080): the command buffers are committed already; a fence (the engine's frame
// fence, or 0) is signaled once everything committed so far has run.
uint64_t rn_frame_submit(uint64_t fence) {
    RnSync *f = PTR(fence);
    COUNT(n_submit);
    commit_pending();
    if (f) {
        uint64_t v = ++f->next;
        rn_queue_signal(f->event, v);
        f->target = v;
        frame_submitted(f, v);
        static int fs = -1; if (fs < 0) fs = getenv("RT_RN_FRAMESYNC") != NULL;   // debugging: no frames in flight
        if (fs) [RN_OBJ(id<MTLSharedEvent>, f->event) waitUntilSignaledValue:v timeoutMS:1000];
    }
    return 0;   // VK_SUCCESS: the engine checks for device loss
}

// ---------------- swap chain (idSwapChain) ----------------
// +0x8 HWND, +0x18 recreate wanted, +0x1c/+0x20 size, +0x30 platform swap chain, +0x38[] images (idImage *),
// +0x78 current index, +0x7c present mode, +0x80 count, +0x84 previous index, +0x88 deferred index, +0x90,
// +0x98 frame serial, +0xa0 serial of the last acquire, +0xa8 acquired mask
enum { SW_HWND = 0x8, SW_RECREATE = 0x18, SW_W = 0x1c, SW_H = 0x20, SW_PLATFORM = 0x30, SW_IMAGES = 0x38,
       SW_INDEX = 0x78, SW_MODE = 0x7c, SW_COUNT = 0x80, SW_PREV = 0x84, SW_DEFERRED = 0x88, SW_SERIAL = 0x98,
       SW_ACQUIRED_AT = 0xa0, SW_ACQUIRED = 0xa8 };
enum {
    G_MEM_ALLOC = GA(0x140357240, 0x1403571b0), G_IMAGE_CTOR = GA(0x141c3b400, 0x141c45770), G_IMAGE_SETNAME = GA(0x141d67870, 0x141d71bb0),
    G_IMAGE_WRAP = GA(0x141c48760, 0x141c52ad0),      // (img, image, view, format, w, h): an image the platform owns
    G_BIND_BACKBUFFER = GA(0x141d0a6c0, 0x141d14a00), // (swap, target, view)
    G_TARGET_SIZE = GA(0x141c743c0, 0x141c7e730),     // (target, w, h, 1)
    G_LOCK = GA(0x1403e4de0, 0x1403e4cf0), G_UNLOCK = GA(0x1403e4e20, 0x1403e4d30),
};
#define PRESENT_MODE_CVAR GA(0x1466e4020ull, 0x1466f7e20ull)   // -> cvar; +8: the present mode the swap chain was made with
#define SWAP_VALID GA(0x14667ec19ull, 0x146692a19ull)
#define SWAP_IMAGES 3
#define API_BGRA8 44                        // the format number the engine keeps for its swap chain images

typedef struct RnSwap { void *layer; uint32_t w, h; RnImage *img[SWAP_IMAGES]; uint64_t idimage[SWAP_IMAGES]; } RnSwap;

// HDR (r_hdrDisplay 1 on an EDR display): the engine's HDR10 path, PQ-encoded Rec.2020 in A2B10G10R10, shown by
// the layer as ITU-R 2100 PQ. The original Recreate's decision (141d09e60..): HDR active = 0x14667ec1a.
#define API_A2B10G10R10 64
#define HDR_ACTIVE GA(0x14667ec1aull, 0x146692a1aull)
#define HDR_CVAR GA(0x1466e7780ull, 0x1466fb580ull)             // -> r_hdrDisplay; +8 its value
// ray tracing: the cvar objects (-> cvar; +8 its value), the engine's RT-supported flag, and idCVar's set-value
// (cvar, value, 1), only ever given 0 or 1 here
#define CV_USE_RT GA(0x1466e3ea0ull, 0x1466f7ca0ull)           // r_useRayTracing
#define CV_RT_REFLECTIONS GA(0x146687fc0ull, 0x14669bdc0ull)   // r_raytracedReflections
#define CV_RT_OPAQUE GA(0x146685360ull, 0x146699160ull)        // r_rayTraceOpaque
#define RT_SUPPORTED GA(0x14667ec50ull, 0x146692a50ull)
#define G_CVAR_SET GA(0x140376190ull, 0x140376100ull)
// vsync: CAMetalLayer.displaySyncEnabled is macOS only (iOS always syncs to the display)
#if TARGET_OS_OSX
#define RN_SET_VSYNC(l, v) ((l).displaySyncEnabled = (v))
#define RN_GET_VSYNC(l) ((l).displaySyncEnabled)
#define RN_MAX_FPS() ((double)NSScreen.mainScreen.maximumFramesPerSecond)
#else
#define RN_SET_VSYNC(l, v) ((void)(v))
#define RN_GET_VSYNC(l) YES
#define RN_MAX_FPS() ((double)UIScreen.mainScreen.maximumFramesPerSecond)
#endif
static bool hdr_on, hdr_asked;
float rn_hdr_max_nits = 1000, rn_hdr_min_nits = 0.001f;   // vkSetHdrMetadataEXT (rn_device.m)
// The displays' EDR headroom, read on the main thread (AppKit's screen list isn't reliable on the render thread) and
// cached; the render thread never waits for the main thread (it may be waiting on this one).
static _Atomic double edr_potential;
#if TARGET_OS_OSX
static void edr_refresh(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CGFloat v = 1;
        for (NSScreen *sc in NSScreen.screens) v = MAX(v, sc.maximumPotentialExtendedDynamicRangeColorComponentValue);
        if (v != edr_potential) RN_LOG("display: EDR headroom %.1f (%lu screens)\n", v, (unsigned long)NSScreen.screens.count);
        edr_potential = v;
    });
}
__attribute__((constructor)) static void edr_init(void) { edr_refresh(); }
#else
// iOS: HDR output is not offered (the layer stays SDR)
__attribute__((unused)) static _Atomic double edr_unused;
#endif
static bool display_edr(void) {
#if !TARGET_OS_OSX
    return false;
#else
    if (getenv("RT_FORCE_HDR")) return true;
    if (NSThread.isMainThread) { CGFloat v = 1; for (NSScreen *sc in NSScreen.screens) v = MAX(v, sc.maximumPotentialExtendedDynamicRangeColorComponentValue); edr_potential = v; }
    else edr_refresh();
    return edr_potential == 0 || edr_potential > 1.0;   // not read yet: trust the setting
#endif
}

static RnImage *swap_texture(uint32_t w, uint32_t h) {
    MTLPixelFormat pf = hdr_on ? MTLPixelFormatRGB10A2Unorm : MTLPixelFormatBGRA8Unorm;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                  width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    RnImage *im = calloc(1, sizeof *im);
    im->ci = (VkImageCreateInfo){.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D,
        .format = hdr_on ? API_A2B10G10R10 : API_BGRA8, .extent = {w, h, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = 1, .usage = 0x17};
    im->format = pf;
    im->desc = RN_RETAIN(d);
    if (rn_untracked()) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    im->tex = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d]);
    rn_resident(im->tex, true);
    return im;
}

// 141d098b0: idSwapChain::Recreate(swap, width, height)
void rn_swap_recreate(CPU *c) {
    uint64_t sw = A0; uint32_t w = (uint32_t)A1, h = (uint32_t)A2;
    if (!w || !h) return;
    RnSwap *s = PTR(rd64(sw + SW_PLATFORM));
    if (!s) {
        s = calloc(1, sizeof *s);
        s->layer = rt_window_metal_layer(rd64(sw + SW_HWND));
        if (!s->layer) RN_LOG("swap chain: no CAMetalLayer for HWND 0x%llx\n", (unsigned long long)rd64(sw + SW_HWND));
    }
    uint64_t hcv = rd64(HDR_CVAR);
    bool want = hcv && rd32(hcv + 8) != 0;
    hdr_asked = want;
    hdr_on = want;   // the setting decides; with no EDR headroom macOS tone-maps the PQ image to SDR
    if (want && !display_edr()) RN_LOG("swap chain: HDR on, but macOS reports no EDR headroom (HDR off for this display in System Settings?)\n");
    RN_LOG("swap chain: r_hdrDisplay %d\n", hcv ? (int)rd32(hcv + 8) : -1);
    wr8(HDR_ACTIVE, hdr_on);
    CAMetalLayer *layer = (__bridge CAMetalLayer *)s->layer;
    if (layer) {
        layer.device = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        layer.pixelFormat = hdr_on ? MTLPixelFormatRGB10A2Unorm : MTLPixelFormatBGRA8Unorm;
        layer.wantsExtendedDynamicRangeContent = hdr_on;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(hdr_on ? kCGColorSpaceITUR_2100_PQ : kCGColorSpaceSRGB);
        layer.colorspace = cs; CGColorSpaceRelease(cs);
        layer.EDRMetadata = hdr_on ? [CAEDRMetadata HDR10MetadataWithMinLuminance:rn_hdr_min_nits maxLuminance:rn_hdr_max_nits opticalOutputScale:100] : nil;
        RN_LOG("swap chain: %s\n", hdr_on ? "HDR10 (PQ, Rec.2020) on an EDR display" : "SDR");
        layer.framebufferOnly = NO;          // Present copies into the drawable
        layer.drawableSize = CGSizeMake(w, h);   // Core Animation scales it to the window
        // three drawables: with two, nextDrawable blocks the engine's render thread until the compositor gives one
        // back (up to a refresh or more), which showed as uneven frames; vsync only when the engine asks for it
        layer.maximumDrawableCount = 3;
        uint64_t pm = rd64(PRESENT_MODE_CVAR);
        RN_SET_VSYNC(layer, pm ? rd32(pm + 8) != 0 : YES);
        RN_LOG("swap chain: vsync %s (present mode %u)\n", RN_GET_VSYNC(layer) ? "on" : "off", pm ? rd32(pm + 8) : 99);
    }
    s->w = w; s->h = h;
    for (int i = 0; i < SWAP_IMAGES; i++) {
        uint64_t img = s->idimage[i];   // the engine's slots hold stale values until the first create
        if (!img) {
            uint64_t m[2] = {0x138, 0x45};
            img = guest_call(c, G_MEM_ALLOC, 2, m);
            uint64_t k[1] = {img};
            guest_call(c, G_IMAGE_CTOR, 1, k);
            static char names[SWAP_IMAGES][16];
            snprintf(names[i], sizeof names[i], "_swapChain%d", i);
            uint64_t n[2] = {img, (uint64_t)(uintptr_t)names[i]};
            guest_call(c, G_IMAGE_SETNAME, 2, n);
            s->idimage[i] = img;
        }
        wr64(sw + SW_IMAGES + 8ull * i, img);
        // the old texture objects stay referenced by views the engine may still hold this frame: not freed here
        s->img[i] = swap_texture(w, h);
        uint32_t api = hdr_on ? API_A2B10G10R10 : API_BGRA8;
        uint64_t view = rn_view_whole(s->img[i], api);
        uint64_t a[6] = {img, RN_TOKEN(s->img[i]), view, api, w, h};
        guest_call(c, G_IMAGE_WRAP, 6, a);
    }
    wr64(sw + SW_PLATFORM, RN_TOKEN(s));
    wr32(sw + SW_COUNT, SWAP_IMAGES);
    wr32(sw + SW_INDEX, 0);
    wr32(sw + SW_DEFERRED, 0xffffffff);
    wr64(sw + 0x90, 0);
    wr64(sw + SW_SERIAL, 0);
    wr64(sw + SW_ACQUIRED_AT, ~0ull);
    wr32(sw + SW_ACQUIRED, 0);
    wr8(sw + SW_RECREATE, 0);
    wr32(sw + SW_W, w); wr32(sw + SW_H, h);
    uint64_t cv = rd64(PRESENT_MODE_CVAR);
    if (cv) wr32(sw + SW_MODE, rd32(cv + 8));
    wr8(SWAP_VALID, 1);
    RN_LOG("swap chain: %ux%u, %d images (native)\n", w, h, SWAP_IMAGES);
}

// 141d09280: idSwapChain::AcquireBackbuffer(swap, target)
void rn_swap_acquire(CPU *c) {
    uint64_t sw = A0, target = A1;
    uint64_t serial = rd64(sw + SW_SERIAL);
    if (rd64(sw + SW_ACQUIRED_AT) == serial) return;   // this frame's image is acquired already
    RnSwap *s = PTR(rd64(sw + SW_PLATFORM));
    if (!s) {   // no swap chain yet: ask for one, as the engine does
        wr8(sw + SW_RECREATE, 1);
        return;
    }
    wr64(sw + SW_ACQUIRED_AT, serial);
    COUNT(n_acquire);
    uint32_t n = rd32(sw + SW_COUNT), cur = rd32(sw + SW_INDEX);
    wr32(sw + SW_PREV, cur);
    uint32_t idx = (cur + 1) % (n ? n : 1);
    wr32(sw + SW_INDEX, idx);
    wr32(sw + SW_ACQUIRED, rd32(sw + SW_ACQUIRED) | 1u << idx);
    static int test = -1;
    if (test < 0) test = getenv("RT_RN_TESTCOLOR") != NULL;
    if (test && idx < SWAP_IMAGES) {   // debug: the image starts each frame cleared, to check the output path alone
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = RN_OBJ(id<MTLTexture>, s->img[idx]->tex);
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        double t = (double)serial / 120.0;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.5 + 0.5 * sin(t), 0.2, 0.5 + 0.5 * cos(t), 1);
        void *cb = rn_cb_new();
        id<MTLRenderCommandEncoder> re = (__bridge_transfer id<MTLRenderCommandEncoder>)rn_cb_encoder(cb, RN_ENC_RENDER, rp, NULL);
        rn_order_begin((__bridge void *)re, RN_ENC_RENDER); rn_order_end((__bridge void *)re, RN_ENC_RENDER);
        [re endEncoding];
        rn_cb_commit(cb);
    }
    uint64_t img = rd64(sw + SW_IMAGES + 8ull * idx);
    uint64_t a[3] = {sw, target, rd64(img + IMG_VIEW)};
    guest_call(c, G_BIND_BACKBUFFER, 3, a);
    wr64(target + 0x70, 0);
    uint64_t t[4] = {target, rd32(sw + SW_W), rd32(sw + SW_H), 1};
    guest_call(c, G_TARGET_SIZE, 4, t);
}

// 141d09670: idSwapChain::Present(swap, ?, queue, lock, deferred): the 5th argument (the engine reads it at
// [rbp+0x60] = entry rsp+0x28) says to present swap+0x88 instead of the current image
void rn_swap_present(CPU *c) {
    uint64_t sw = A0, lock = A3;
    bool deferred = (uint8_t)AN(4);
    uint32_t idx = deferred ? rd32(sw + SW_DEFERRED) : rd32(sw + SW_INDEX);
    uint32_t mask = rd32(sw + SW_ACQUIRED);
    bool acquired = idx < 32 && (mask >> idx) & 1;
    if (idx < 32) wr32(sw + SW_ACQUIRED, mask & ~(1u << idx));
    uint64_t l[2] = {lock, 1};
    bool locked = lock && (uint8_t)guest_call(c, G_LOCK, 2, l);
    COUNT(n_present);
    {   // debugging: present calls vs images actually shown, per wall-clock second
        static uint64_t t0; static uint32_t calls, shown, notacq, defer;
        uint64_t now = rn_now(); if (!t0) t0 = now;
        calls++; if (deferred) defer++;
        { extern _Atomic uint64_t rn_capture_presents; rn_capture_presents++; }
        if (acquired && idx < SWAP_IMAGES) shown++; else notacq++;
        if (now - t0 >= 5000000000ull) {
            double sec = (now - t0) / 1e9;
            RN_LOG("present calls: %.1f/s, shown %.1f/s, not acquired %.1f/s, deferred %.1f/s\n",
                   calls / sec, shown / sec, notacq / sec, defer / sec);
            t0 = now; calls = shown = notacq = defer = 0;
            extern bool rn_rt_enabled(void);
            if (rn_rt_enabled()) RN_LOG("rt cvars: r_useRayTracing %d, r_raytracedReflections %d, r_rayTraceOpaque %d, rt flag %d\n",
                (int)rd32(rd64(CV_USE_RT) + 8), (int)rd32(rd64(CV_RT_REFLECTIONS) + 8), (int)rd32(rd64(CV_RT_OPAQUE) + 8), (int)rd8(RT_SUPPORTED));
        }
    }
    static int rt_seen = -1;   // the value last seen once the saved choice was applied (-1: not yet)
    if (__atomic_exchange_n(&rt_apply_saved, 0, __ATOMIC_ACQ_REL)) {   // the profile loaded: the player's ray tracing choice
        int want = rt_saved_choice();
        if (want >= 0 && (int)rd32(rd64(CV_USE_RT) + 8) != want) {
            uint64_t a[3] = {CV_USE_RT, (uint64_t)want, 1}; guest_call(c, G_CVAR_SET, 3, a);
            RN_LOG("rt: r_useRayTracing %d (the saved choice)\n", want);
        }
        rt_seen = (int)rd32(rd64(CV_USE_RT) + 8) != 0;
    } else if (rt_seen >= 0) {   // the player changed it (menu): saved, except in test runs that force it
        int v = (int)rd32(rd64(CV_USE_RT) + 8) != 0;
        if (v != rt_seen) {
            rt_seen = v;
            extern bool rn_capturing(void);
            if (!getenv("RT_RN_RT_FORCE") && !getenv("RT_RN_RT_OPAQUE") && !rn_capturing()) {
                FILE *f = fopen(rt_choice_path(), "w"); if (f) { fputc('0' + v, f); fclose(f); }
                RN_LOG("rt: r_useRayTracing %d saved\n", v);
            }
        }
    }
    {   // test runs (RT_RN_RT_FORCE=1): r_useRayTracing 1 over the profile's setting, through the engine's cvar setter
        extern bool rn_capturing(void);
        static int force = -1; if (force < 0) force = getenv("RT_RN_RT_FORCE") != NULL || (rn_capturing() && rn_rt_enabled());   // (the capture run: its ray tracing shaders too)
        // RT_RN_RT_FORCE_AT=N: off until the Nth present, then on (the player turning ray tracing on in a level)
        static int force_at = -1; static uint64_t presents; if (force_at < 0) force_at = getenv("RT_RN_RT_FORCE_AT") ? atoi(getenv("RT_RN_RT_FORCE_AT")) : 0;
        static double t0; if (!t0) t0 = CFAbsoluteTimeGetCurrent();   // (N: seconds since the first present)
        (void)presents;
        if (force_at && CFAbsoluteTimeGetCurrent() - t0 < force_at) { force = 0;
            if (rd32(rd64(CV_USE_RT) + 8) != 0) { uint64_t a[3] = {CV_USE_RT, 0, 1}; guest_call(c, G_CVAR_SET, 3, a); }
        } else if (force_at) force = 1;
        if (force && rd32(rd64(CV_USE_RT) + 8) == 0) { uint64_t a[3] = {CV_USE_RT, 1, 1}; guest_call(c, G_CVAR_SET, 3, a); }
        static int opaque = -1; if (opaque < 0) opaque = getenv("RT_RN_RT_OPAQUE") != NULL;   // the engine's all-ray-traced debug view
        if (opaque && rd32(rd64(CV_RT_OPAQUE) + 8) == 0) { uint64_t a[3] = {CV_RT_OPAQUE, 1, 1}; guest_call(c, G_CVAR_SET, 3, a); }
        {   // debugging: ~/Library/Caches/DOOMEternal-recomp/rt-opaque holding 0/1 switches that view as the game runs
            static uint32_t polls; static char fp[1024]; static int last = -1;
            if (!fp[0]) snprintf(fp, sizeof fp, "%s/Library/Caches/DOOMEternal-recomp/rt-opaque", getenv("HOME") ? getenv("HOME") : "/tmp");
            if (polls++ % 20 == 0) { FILE *f = fopen(fp, "r"); int v;
                if (f) { if (fscanf(f, "%d", &v) == 1 && v != last) { last = v; uint64_t a[3] = {CV_RT_OPAQUE, (uint64_t)(v != 0), 1}; guest_call(c, G_CVAR_SET, 3, a); RN_LOG("rt: all-ray-traced view %d\n", v != 0); } fclose(f); } }
        }
    }
    hitch_check();
    rn_prof_frame();
    rn_dbg_frame_presented();
    RnSwap *s = PTR(rd64(sw + SW_PLATFORM));
    if (acquired && s && s->layer && idx < SWAP_IMAGES) {
        @autoreleasepool {
            CAMetalLayer *layer = (__bridge CAMetalLayer *)s->layer;
            // debugging: ~/Library/Caches/DOOMEternal-recomp/present holds "vsync drawables min-ms" (pacing A/B, live)
            static double min_s; static uint32_t polls;
            if (++polls % 120 == 0) {
                static char path[512];
                if (!path[0]) snprintf(path, sizeof path, "%s/Library/Caches/DOOMEternal-recomp/present", getenv("HOME") ? getenv("HOME") : "/tmp");
                FILE *pf = fopen(path, "r"); int vs, nd; double ms;
                if (pf) {
                    if (fscanf(pf, "%d %d %lf", &vs, &nd, &ms) == 3 && (RN_GET_VSYNC(layer) != (vs != 0) ||
                        layer.maximumDrawableCount != (NSUInteger)nd || min_s != ms / 1000)) {
                        RN_SET_VSYNC(layer, vs != 0); layer.maximumDrawableCount = nd >= 2 && nd <= 3 ? nd : 3; min_s = ms / 1000;
                        RN_LOG("present: vsync %d, %lu drawables, min %.1f ms\n", vs, (unsigned long)layer.maximumDrawableCount, ms);
                    }
                    fclose(pf);
                }
            }
            uint64_t t_nd = rn_now();
            id<CAMetalDrawable> d = [layer nextDrawable];
            {   // time the render thread spends waiting for a drawable (logged with the pacing and in hitch lines)
                uint64_t w = rn_now() - t_nd; nd_wait_frame = w;
                static uint64_t sum, mx; static uint32_t n;
                sum += w; if (w > mx) mx = w;
                if (++n % 600 == 0) { RN_LOG("nextDrawable wait: %.2f ms avg, %.1f max\n", sum / 600 / 1e6, mx / 1e6); sum = mx = 0; }
            }
            id<MTLTexture> src = RN_OBJ(id<MTLTexture>, s->img[idx]->tex);
            if (d && src) {
                void *cb = rn_cb_new();
                rn_dbg_present(cb, (__bridge void *)src);
                id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
                rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
                NSUInteger w = MIN(src.width, d.texture.width), h = MIN(src.height, d.texture.height);
                [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(w, h, 1) toTexture:d.texture destinationSlice:0 destinationLevel:0
                 destinationOrigin:MTLOriginMake(0, 0, 0)];
                rn_order_end((__bridge void *)b, RN_ENC_BLIT);
                [b endEncoding];
                double submitted = last_submit;
                [d addPresentedHandler:^(id<MTLDrawable> dr) {
                    static double sum; static uint32_t n, missed;
                    if (dr.presentedTime == 0) { missed++; return; }
                    sum += dr.presentedTime - submitted;
                    // pacing: how long each frame stayed on screen, in display refreshes (1/2/3+)
                    static double prev, t0; static uint32_t held[4];
                    static double hz; if (!hz) hz = RN_MAX_FPS();
                    if (prev) { int r = (int)((dr.presentedTime - prev) * hz + 0.5); held[r < 1 ? 1 : r > 3 ? 3 : r]++; }
                    prev = dr.presentedTime;
                    if (++n % 600 == 0) {
                        RN_LOG("submit -> on screen: %.1f ms avg (%u dropped); on screen for 1/2/3+ refreshes: %u/%u/%u (%.0f Hz), %.1f fps\n",
                               sum / 600 * 1000, missed, held[1], held[2], held[3], hz, t0 ? 600 / (dr.presentedTime - t0) : 0.0);
                        t0 = dr.presentedTime;
                        sum = 0; missed = 0; held[1] = held[2] = held[3] = 0;
                    }
                }];
                if (rn_m4) {   // the queue waits for the drawable, signals it after the copy; then it's presented
                    static __weak CAMetalLayer *resident_layer;
                    if (resident_layer != layer) { if (@available(macOS 26.0, *)) rn_mtl_residency((__bridge void *)layer.residencySet); resident_layer = layer; }
                    id<MTL4CommandQueue> q = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4();
                    [q waitForDrawable:d];
                    rn_cb_commit(cb);
                    [q signalDrawable:d];
                    if (min_s > 0) [d presentAfterMinimumDuration:min_s]; else [d present];
                } else {
                    id<MTLCommandBuffer> b3 = RN_OBJ(id<MTLCommandBuffer>, cb);
                    if (min_s > 0) [b3 presentDrawable:d afterMinimumDuration:min_s]; else [b3 presentDrawable:d];
                    rn_cb_commit(cb);
                }
            }
        }
    }
    wr64(sw + 0x90, 0);
    wr32(sw + SW_DEFERRED, 0xffffffff);
    uint64_t cv = rd64(PRESENT_MODE_CVAR);
    if (cv && rd32(cv + 8) != rd32(sw + SW_MODE)) wr8(sw + SW_RECREATE, 1);
    {   // r_hdrDisplay changed (the menu, or the command line after the first create): a new swap chain
        uint64_t hcv = rd64(HDR_CVAR);
        bool want = hcv && rd32(hcv + 8) != 0;
        if (want != hdr_asked) wr8(sw + SW_RECREATE, 1);
    }
    if (locked) { uint64_t u[1] = {lock}; guest_call(c, G_UNLOCK, 1, u); }
}
