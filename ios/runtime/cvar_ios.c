// iOS memory: the game's own settings (cvars) that size its big pools, changed where the game sets them. The command
// line and config files can't: the presets reset them, and the config runs before most are registered.
//
// ios/Makefile builds gen/code_0083.c with two functions renamed (*__ios); these wrap them:
//   140375660 idCVar::idCVar(cvar, name, default string, flags, description, ...): a default replaced by name
//   140376250 idCVar::SetInteger(cvar, value, ...): the texture quality presets' texture pool size capped
// RT_CVAR_DEFAULTS="name=value,name=value" adds to (or replaces) the defaults below; RT_TEX_POOL_MB caps the pool
// (0: no cap).
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "cpu.h"
void rt_log(const char *fmt, ...);
void F_140375660__ios(CPU *c);
void F_140376250__ios(CPU *c);

static const char *const defaults[][2] = {
    { "r_worldGeometryManagerPoolSize", "512" },       // world geometry GPU buffer, 672 MB
    { "r_worldGeometryManagerPoolCapacity", "512" },
    { "vulkan_stagingBufferSizeMB", "64" },            // two upload buffers (CPU and GPU visible), 128 MB each
    // the shadow atlas (a 32-bit depth texture) is made at startup from these defaults, 8192x4096 tiles of 2048 (129 MB);
    // the shadow quality preset later lowers the cvars to these values, but the atlas made at startup stays
    { "r_shadowAtlasWidth", "4096" },
    { "r_shadowAtlasHeight", "2048" },
    { "r_shadowAtlasTileSize", "1024" },
};
static const char *find(const char *name) {
    static char *env; static int init;
    if (!init) { init = 1; const char *e = getenv("RT_CVAR_DEFAULTS"); if (e && *e) env = strdup(e); }
    if (env) {   // "name=value,..."
        size_t n = strlen(name);
        for (char *p = env; p && *p; ) {
            char *comma = strchr(p, ',');
            if (!strncmp(p, name, n) && p[n] == '=') {
                static char out[16][32]; static int k; char *o = out[k++ & 15];
                size_t len = comma ? (size_t)(comma - p - n - 1) : strlen(p + n + 1);
                if (len > 31) len = 31;
                memcpy(o, p + n + 1, len); o[len] = 0; return o;
            }
            p = comma ? comma + 1 : NULL;
        }
    }
    for (size_t i = 0; i < sizeof defaults / sizeof defaults[0]; i++) if (!strcmp(name, defaults[i][0])) return defaults[i][1];
    return NULL;
}
void F_140375660(CPU *c) {
    const char *name = (const char *)(uintptr_t)c->rdx, *v = name ? find(name) : NULL;
    if (v) { rt_log("[ios] cvar %s default %s -> %s\n", name, (const char *)(uintptr_t)c->r8, v); c->r8 = (uint64_t)(uintptr_t)v; }
    F_140375660__ios(c);
}
void F_140376250(CPU *c) {
    if (c->rcx == 0x146b24620ull) {   // is_poolSize
        static int cap = -1;
        if (cap < 0) { const char *e = getenv("RT_TEX_POOL_MB"); cap = e && *e ? atoi(e) : 512; }
        if (cap > 0 && (uint32_t)c->rdx > (uint32_t)cap) { rt_log("[ios] texture pool %u MB capped at %d MB\n", (unsigned)(uint32_t)c->rdx, cap); c->rdx = (uint32_t)cap; }
    }
    F_140376250__ios(c);
}
