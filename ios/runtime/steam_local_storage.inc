// ---------------- iOS: Steam Cloud files kept on the device (appended to framework/runtime/steam.c by ios/Makefile) ----------------
// Steam is always offline on iOS, where every ISteamRemoteStorage call answered 0 and the game's saves failed
// ("Save Failed '16'"). Here the same calls read and write files in Documents/DOOMEternal-saves/<the cloud file name>,
// and their async results complete at once (Windows layouts: offline results are handed to the game as they are).
#include <dirent.h>
static char ls_root[PATH_MAX];
static const char *ls_path(const char *name, char *buf, size_t n) {
    if (!ls_root[0]) { const char *h = getenv("HOME"); snprintf(ls_root, sizeof ls_root, "%s/Documents/DOOMEternal-saves", h ? h : "."); mkdir(ls_root, 0755); }
    while (*name == '/') name++;
    snprintf(buf, n, "%s/%s", ls_root, name);
    return buf;
}
static int ls_write(const char *name, const void *data, uint32_t size) {
    char p[PATH_MAX], tmp[PATH_MAX + 8]; ls_path(name, p, sizeof p); mkdirs(p);
    snprintf(tmp, sizeof tmp, "%s.tmp", p);
    FILE *f = fopen(tmp, "wb"); if (!f) { rt_log("[steam] local storage: can't write %s\n", p); return 0; }
    int ok = fwrite(data, 1, size, f) == size; ok &= fclose(f) == 0;
    if (ok) ok = rename(tmp, p) == 0; else unlink(tmp);
    static int lg; if (lg++ < 40) rt_log("[steam] local storage: wrote %s (%u bytes)%s\n", name, size, ok ? "" : " FAILED");
    return ok;
}
static int32_t ls_read(const char *name, void *buf, uint32_t off, uint32_t size) {
    char p[PATH_MAX]; FILE *f = fopen(ls_path(name, p, sizeof p), "rb"); if (!f) return -1;
    fseek(f, off, SEEK_SET); size_t r = fread(buf, 1, size, f); fclose(f); return (int32_t)r;
}
static int64_t ls_size(const char *name) { char p[PATH_MAX]; struct stat st; return stat(ls_path(name, p, sizeof p), &st) ? -1 : (int64_t)st.st_size; }
static uint64_t ls_result(int id, const void *data, int size, int handle_at) {   // completes now; the handle is put at handle_at (-1: none)
    pthread_mutex_lock(&smu);
    uint64_t h = next_call++;
    CallResult *r = &results[nresults++ % 256];
    r->handle = h; r->id = id; r->size = size; r->done = 0; memcpy(r->data, data, (size_t)size);
    if (handle_at >= 0) memcpy(r->data + handle_at, &h, 8);
    r->ready_ms = now_ms();
    pthread_mutex_unlock(&smu);
    return h;
}
// async reads: the data waits here for FileReadAsyncComplete
typedef struct { uint64_t h; void *data; uint32_t n; } LsRead;
static LsRead ls_reads[32];
// write streams
typedef struct { uint64_t h; char *name; uint8_t *data; uint32_t n, cap; } LsStream;
static LsStream ls_streams[8]; static uint64_t ls_next_stream = 0x4c53000000000001ull;

static void ls_FileWrite(CPU *c, int i, int s) { RS_NAME(RT_RS_WRITE, 0) RET(ls_write(name, PTR(A2), (uint32_t)A3)); }
static void ls_FileRead(CPU *c, int i, int s) { RS_NAME(RT_RS_READ, 0) int32_t r = ls_read(name, PTR(A2), 0, (uint32_t)A3); RET((uint32_t)(r < 0 ? 0 : r)); }
// FileWriteAsync -> RemoteStorageFileWriteAsyncComplete_t (1331): EResult
static void ls_FileWriteAsync(CPU *c, int i, int s) {
    RS_NAME(RT_RS_WRITE, 0)
    int32_t res = ls_write(name, PTR(A2), (uint32_t)A3) ? 1 : 2;   // k_EResultOK / k_EResultFail
    RET(ls_result(1331, &res, 4, -1));
}
// FileReadAsync(name, offset, size) -> RemoteStorageFileReadAsyncComplete_t (1332), Windows layout: handle @0, EResult @8, offset @12, read @16
static void ls_FileReadAsync(CPU *c, int i, int s) {
    RS_NAME(RT_RS_READ, 0)
    uint32_t off = (uint32_t)A2, n = (uint32_t)A3;
    void *buf = malloc(n ? n : 1); int32_t r = ls_read(name, buf, off, n);
    uint8_t d[24] = {0}; int32_t res = r >= 0 ? 1 : 9; uint32_t got = r > 0 ? (uint32_t)r : 0;   // k_EResultFileNotFound
    memcpy(d + 8, &res, 4); memcpy(d + 12, &off, 4); memcpy(d + 16, &got, 4);
    uint64_t h = ls_result(1332, d, 24, 0);
    pthread_mutex_lock(&smu);
    LsRead *slot = &ls_reads[0];
    for (int k = 0; k < 32; k++) if (!ls_reads[k].h) { slot = &ls_reads[k]; break; }
    free(slot->data); *slot = (LsRead){ h, buf, got };
    pthread_mutex_unlock(&smu);
    RET(h);
}
static void ls_FileReadAsyncComplete(CPU *c, int i, int s) {   // (handle, buffer, size) -> bool
    int ok = 0;
    pthread_mutex_lock(&smu);
    for (int k = 0; k < 32; k++) if (ls_reads[k].h == A1) {
        memcpy(PTR(A2), ls_reads[k].data, (uint32_t)A3 < ls_reads[k].n ? (uint32_t)A3 : ls_reads[k].n);
        free(ls_reads[k].data); ls_reads[k] = (LsRead){0}; ok = 1; break;
    }
    pthread_mutex_unlock(&smu);
    RET(ok);
}
static void ls_FileDelete(CPU *c, int i, int s) { RS_NAME(RT_RS_DELETE, 0) char p[PATH_MAX]; RET(unlink(ls_path(name, p, sizeof p)) == 0); }
static void ls_FileForget(CPU *c, int i, int s) { RET(1); }
static void ls_FileExists(CPU *c, int i, int s) { RS_NAME(RT_RS_READ, 0) RET(ls_size(name) >= 0); }
static void ls_FilePersisted(CPU *c, int i, int s) { RET(1); }
static void ls_GetFileSize(CPU *c, int i, int s) { RS_NAME(RT_RS_READ, 0) int64_t n = ls_size(name); RET((uint32_t)(n < 0 ? 0 : n)); }
static void ls_GetFileTimestamp(CPU *c, int i, int s) { RS_NAME(RT_RS_READ, 0) char p[PATH_MAX]; struct stat st; RET(stat(ls_path(name, p, sizeof p), &st) ? 0 : (uint64_t)st.st_mtime); }
static void ls_GetSyncPlatforms(CPU *c, int i, int s) { RET(0xffffffffu); }
static void ls_SetSyncPlatforms(CPU *c, int i, int s) { RET(1); }
static void ls_FileShare(CPU *c, int i, int s) { RET(0); }
// the file list: every file under the folder, names relative to it
static char **ls_names; static int32_t *ls_sizes; static int ls_n;
static void ls_scan(const char *dir, const char *rel) {
    char p[PATH_MAX]; snprintf(p, sizeof p, "%s%s%s", ls_root, *rel ? "/" : "", rel);
    DIR *d = opendir(p); if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.' || strstr(e->d_name, ".tmp")) continue;
        char r[PATH_MAX]; snprintf(r, sizeof r, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
        char full[PATH_MAX]; snprintf(full, sizeof full, "%s/%s", ls_root, r);
        struct stat st; if (stat(full, &st)) continue;
        if (S_ISDIR(st.st_mode)) { ls_scan(dir, r); continue; }
        ls_names = realloc(ls_names, sizeof *ls_names * (size_t)(ls_n + 1)); ls_sizes = realloc(ls_sizes, sizeof *ls_sizes * (size_t)(ls_n + 1));
        ls_names[ls_n] = strdup(r); ls_sizes[ls_n] = (int32_t)st.st_size; ls_n++;
    }
    closedir(d);
}
static void ls_GetFileCount(CPU *c, int i, int s) {
    char p[PATH_MAX]; ls_path("", p, sizeof p);
    for (int k = 0; k < ls_n; k++) free(ls_names[k]);   // (names handed out earlier: the game copies them at once)
    ls_n = 0; ls_scan(ls_root, "");
    RET((uint32_t)ls_n);
}
static void ls_GetFileNameAndSize(CPU *c, int i, int s) {
    int k = (int)A1;
    if (k < 0 || k >= ls_n) { if (A2) wr32(A2, 0); RET(0); return; }
    if (A2) wr32(A2, (uint32_t)ls_sizes[k]);
    RET((uint64_t)(uintptr_t)ls_names[k]);
}
static void ls_GetQuota(CPU *c, int i, int s) { if (A1) wr64(A1, 1ull << 30); if (A2) wr64(A2, 1ull << 30); RET(1); }
static void ls_StreamOpen(CPU *c, int i, int s) {
    RS_NAME(RT_RS_STREAM, ~0ull)
    pthread_mutex_lock(&smu);
    uint64_t h = ~0ull;
    for (int k = 0; k < 8; k++) if (!ls_streams[k].h) { ls_streams[k] = (LsStream){ ls_next_stream++, strdup(name), NULL, 0, 0 }; h = ls_streams[k].h; break; }
    pthread_mutex_unlock(&smu);
    RET(h);
}
static LsStream *ls_stream(uint64_t h) { for (int k = 0; k < 8; k++) if (ls_streams[k].h == h) return &ls_streams[k]; return NULL; }
static void ls_StreamChunk(CPU *c, int i, int s) {
    pthread_mutex_lock(&smu); LsStream *st = ls_stream(A1); int ok = st != NULL;
    if (st) { uint32_t n = (uint32_t)A3; if (st->n + n > st->cap) { st->cap = (st->n + n) * 2; st->data = realloc(st->data, st->cap); } memcpy(st->data + st->n, PTR(A2), n); st->n += n; }
    pthread_mutex_unlock(&smu); RET(ok);
}
static void ls_StreamEnd(CPU *c, int commit) {
    pthread_mutex_lock(&smu); LsStream *st = ls_stream(A1); LsStream copy = st ? *st : (LsStream){0}; if (st) *st = (LsStream){0}; pthread_mutex_unlock(&smu);
    int ok = copy.h && (!commit || ls_write(copy.name, copy.data, copy.n));
    free(copy.name); free(copy.data); RET(ok);
}
static void ls_StreamClose(CPU *c, int i, int s) { ls_StreamEnd(c, 1); }
static void ls_StreamCancel(CPU *c, int i, int s) { ls_StreamEnd(c, 0); }
static void ls_CloudOn(CPU *c, int i, int s) { RET(1); }
static void ls_SetCloudForApp(CPU *c, int i, int s) { }
__attribute__((constructor)) static void steam_local_storage(void) {   // (after steam_slots: later in this file)
    if (!rt_game.steam_remote_storage) return;
    static const slotfn rs[] = { ls_FileWrite, ls_FileRead, ls_FileWriteAsync, ls_FileReadAsync, ls_FileReadAsyncComplete,
        ls_FileForget, ls_FileDelete, ls_FileShare, ls_SetSyncPlatforms, ls_StreamOpen, ls_StreamChunk, ls_StreamClose,
        ls_StreamCancel, ls_FileExists, ls_FilePersisted, ls_GetFileSize, ls_GetFileTimestamp, ls_GetSyncPlatforms,
        ls_GetFileCount, ls_GetFileNameAndSize, ls_GetQuota, ls_CloudOn, ls_CloudOn, ls_SetCloudForApp };
    for (size_t k = 0; k < sizeof rs / sizeof *rs; k++) impl[IF_REMOTESTORAGE][k] = rs[k];
}
