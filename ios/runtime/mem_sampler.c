// Diagnostic: which call sites hold the live malloc memory. Enabled with RT_MEM_SAMPLE=1 (devicectl --environment-variables)
// or a file Documents/mem_sample that starts with 1.
//
// libmalloc calls malloc_logger on every allocation and free. One allocation in SAMPLE_EVERY (chosen by its address) is
// recorded with a short frame-pointer backtrace and removed again when it is freed; the live bytes per backtrace, scaled
// up, are what rt_mem_sampler_report() logs ([memsite] lines). Everything here uses static or mmap memory: it runs inside malloc.
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <os/lock.h>
void rt_log(const char *fmt, ...);

typedef void (malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip);
extern malloc_logger_t *malloc_logger;

#define SAMPLE_EVERY 8
#define NFRAMES 8
#define BIG (256u << 10)   // blocks this size and up: every one recorded, at its own size (no scaling)
#define PTR_SLOTS (1u << 22)
#define SITE_SLOTS (1u << 15)
typedef struct { uintptr_t ptr; uint32_t site; uint32_t size; uint16_t tag; } PtrRec;
typedef struct { uint64_t key; uintptr_t fr[NFRAMES]; int64_t bytes; int64_t count; int tag; } Site;
#define NTAGS 512
static int64_t tag_bytes[NTAGS];   // live bytes per game memory tag + 1 (0: none, not the game's heap)
static pthread_key_t tag_key; static int tags_on;
static PtrRec *ptrs;
static Site *sites;
static os_unfair_lock mu = OS_UNFAIR_LOCK_INIT;
// The re-entry guard is a pthread key, not _Thread_local: a _Thread_local variable is allocated with malloc the first time
// a thread touches it, which would call this hook again. Darwin keeps pthread keys in the thread itself (no malloc).
static pthread_key_t in_hook_key;

static inline int sampled(uintptr_t p) { return ((p >> 4) * 0x9E3779B1u >> 7) % SAMPLE_EVERY == 0; }
static uint32_t site_for(const uintptr_t *fr, int n) {
    uint64_t k = 1469598103934665603ull;
    for (int i = 0; i < n; i++) { k ^= fr[i]; k *= 1099511628211ull; }
    if (!k) k = 1;
    uint32_t i = (uint32_t)(k >> 7) & (SITE_SLOTS - 1);
    for (uint32_t probe = 0; probe < SITE_SLOTS; probe++, i = (i + 1) & (SITE_SLOTS - 1)) {
        if (sites[i].key == k) return i;
        if (!sites[i].key) { sites[i].key = k; memcpy(sites[i].fr, fr, (size_t)n * sizeof *fr); return i; }
    }
    return 0;
}
static void rec_add(uintptr_t p, uint32_t size, const uintptr_t *fr, int n, int tag) {
    uint32_t s = site_for(fr, n), i = (uint32_t)((p >> 4) * 0x9E3779B1u) & (PTR_SLOTS - 1);
    for (uint32_t probe = 0; probe < 64; probe++, i = (i + 1) & (PTR_SLOTS - 1))
        if (!ptrs[i].ptr || ptrs[i].ptr == p) {   // (a stale record for a recycled address is replaced)
            if (ptrs[i].ptr > 1) { sites[ptrs[i].site].bytes -= ptrs[i].size; sites[ptrs[i].site].count--; tag_bytes[ptrs[i].tag] -= ptrs[i].size; }
            ptrs[i] = (PtrRec){p, s, size, (uint16_t)tag}; sites[s].bytes += size; sites[s].count++; sites[s].tag = tag; tag_bytes[tag] += size; return;
        }
}
static void rec_del(uintptr_t p) {
    uint32_t i = (uint32_t)((p >> 4) * 0x9E3779B1u) & (PTR_SLOTS - 1);
    for (uint32_t probe = 0; probe < 64; probe++, i = (i + 1) & (PTR_SLOTS - 1)) {
        if (!ptrs[i].ptr) return;
        if (ptrs[i].ptr == p) { sites[ptrs[i].site].bytes -= ptrs[i].size; sites[ptrs[i].site].count--; tag_bytes[ptrs[i].tag] -= ptrs[i].size; ptrs[i].ptr = (uintptr_t)1; return; }   // 1 = tombstone
    }
}
static int walk(uintptr_t *out, int max) {   // frame-pointer walk (arm64: [fp] = caller fp, [fp+8] = return address)
    uintptr_t *fp = (uintptr_t *)__builtin_frame_address(0); int n = 0;
    while (fp && n < max + 3 && ((uintptr_t)fp & 7) == 0 && (uintptr_t)fp > 0x100000000ull) {
        uintptr_t ra = fp[1] & 0x0000007FFFFFFFFFull;   // (strip pointer authentication)
        if (n >= 3) out[n - 3] = ra;                    // skip the hook and libmalloc's own frames
        n++;
        uintptr_t *next = (uintptr_t *)fp[0];
        if (next <= fp || (uintptr_t)next - (uintptr_t)fp > (1u << 24)) break;
        fp = next;
    }
    return n > 3 ? n - 3 : 0;
}
static void hook(uint32_t type, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t result, uint32_t skip) {
    (void)a1; (void)skip;
    if (pthread_getspecific(in_hook_key)) return;
    pthread_setspecific(in_hook_key, (void *)1);
    uintptr_t fr[NFRAMES]; int n = 0;
    int is_alloc = (type & 2) != 0, is_free = (type & 4) != 0;
    uintptr_t old = is_alloc && is_free ? a2 : (is_free ? a2 : 0), nw = is_alloc ? result : 0;
    size_t size = is_alloc && is_free ? a3 : a2;
    int take = nw && (size >= BIG || sampled(nw));
    if (take) n = walk(fr, NFRAMES);
    if (old || (nw && n)) {
        os_unfair_lock_lock(&mu);
        if (old) rec_del(old);
        if (take && n) { uint64_t w = size >= BIG ? size : (uint64_t)size * SAMPLE_EVERY; int tag = (int)(intptr_t)pthread_getspecific(tag_key); if (tag < 0 || tag >= NTAGS) tag = NTAGS - 1;
                         rec_add(nw, (uint32_t)(w > 0xFFFFFFFFu ? 0xFFFFFFFFu : w), fr, n, tag); }
        os_unfair_lock_unlock(&mu);
    }
    pthread_setspecific(in_hook_key, NULL);
}
__attribute__((constructor(103))) static void mem_sampler_start(void) {
    // on with RT_MEM_SAMPLE=1, or while Documents/mem_sample exists (the app opened from the home screen gets no environment)
    if (!getenv("RT_MEM_SAMPLE")) {
        const char *h = getenv("HOME"); char p[1024]; struct stat st;
        snprintf(p, sizeof p, "%s/Documents/mem_sample", h ? h : "");
        FILE *f = h && !stat(p, &st) ? fopen(p, "r") : NULL; int on = f && fgetc(f) == '1'; if (f) fclose(f);
        if (!on) return;   // (the file starts with 1 to turn it on)
    }
    if (pthread_key_create(&in_hook_key, NULL) || pthread_key_create(&tag_key, NULL)) return;
    ptrs = mmap(NULL, sizeof(PtrRec) * PTR_SLOTS, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    sites = mmap(NULL, sizeof(Site) * SITE_SLOTS, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (ptrs == MAP_FAILED || sites == MAP_FAILED) return;
    tags_on = 1;
    malloc_logger = hook;
}
int rt_mem_tag_swap(int tag) {
    if (!tags_on) return -1;
    int prev = (int)(intptr_t)pthread_getspecific(tag_key);
    pthread_setspecific(tag_key, (void *)(intptr_t)tag);
    return prev;
}
const char *rt_mem_tag_name(int tag);   // memtag_ios.c
static const char *tag_name(int t) { return t == 0 ? "(not the game heap)" : rt_mem_tag_name(t - 1); }
static const char *label(uintptr_t a, char *buf, size_t n) {
    Dl_info di;
    if (dladdr((void *)a, &di) && di.dli_sname) { snprintf(buf, n, "%s+%lu", di.dli_sname, (unsigned long)(a - (uintptr_t)di.dli_saddr)); return buf; }
    if (dladdr((void *)a, &di) && di.dli_fname) { const char *s = strrchr(di.dli_fname, '/'); snprintf(buf, n, "%s+0x%lx", s ? s + 1 : di.dli_fname, (unsigned long)(a - (uintptr_t)di.dli_fbase)); return buf; }
    snprintf(buf, n, "0x%lx", (unsigned long)a); return buf;
}
static int cmp_site(const void *a, const void *b) { int64_t x = sites[*(const int *)a].bytes, y = sites[*(const int *)b].bytes; return x < y ? 1 : x > y ? -1 : 0; }
void rt_mem_sampler_report(void) {
    if (!sites) return;
    static int idx[SITE_SLOTS]; static Site top[24];
    int n = 0, ntop; int64_t total = 0;
    os_unfair_lock_lock(&mu);   // (no logging, and so no malloc, while the lock is held)
    for (uint32_t i = 0; i < SITE_SLOTS; i++) if (sites[i].key && sites[i].bytes > 0) { idx[n++] = (int)i; total += sites[i].bytes; }
    qsort(idx, (size_t)n, sizeof *idx, cmp_site);
    ntop = n < 24 ? n : 24;
    for (int r = 0; r < ntop; r++) top[r] = sites[idx[r]];
    static int64_t tb[NTAGS]; memcpy(tb, tag_bytes, sizeof tb);
    os_unfair_lock_unlock(&mu);
    {   // live bytes per tag, largest first
        int order[NTAGS], nt = 0; for (int t = 0; t < NTAGS; t++) if (tb[t] > (1 << 20)) order[nt++] = t;
        for (int a = 0; a < nt; a++) for (int b = a + 1; b < nt; b++) if (tb[order[b]] > tb[order[a]]) { int x = order[a]; order[a] = order[b]; order[b] = x; }
        char line[1200]; int o = snprintf(line, sizeof line, "[memtag]");
        for (int a = 0; a < nt && a < 24; a++) o += snprintf(line + o, sizeof line - (size_t)o, " %s %lld MB,", tag_name(order[a]), (long long)(tb[order[a]] >> 20));
        rt_log("%s\n", line);
    }
    rt_log("[memsite] live malloc ~%lld MB (blocks under 256 KB sampled 1 in %d, %d sites); top call sites:\n", (long long)(total >> 20), SAMPLE_EVERY, n);
    for (int r = 0; r < ntop; r++) {
        Site *s = &top[r]; char l[6][96], line[800]; int o = snprintf(line, sizeof line, "[memsite] %5lld MB %7lld records %s:", (long long)(s->bytes >> 20), (long long)s->count, tag_name(s->tag));
        for (int f = 0; f < 6 && s->fr[f]; f++) o += snprintf(line + o, sizeof line - (size_t)o, " < %s", label(s->fr[f], l[f], sizeof l[f]));
        rt_log("%s\n", line);
    }
}
