// iOS entry point, replacing boot.c: UIApplicationMain on the main thread, the guest on its own thread.
//
// Game files: <app Documents>/DOOMEternal/ (must contain DOOMEternalx64vk.exe). Documents is visible in the Files app and to
// `devicectl device copy`; DOOM_GAME_DIR overrides it.
#import <UIKit/UIKit.h>
#include <malloc/malloc.h>
#include <sys/mman.h>
#import <AVFAudio/AVFAudio.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <sys/stat.h>
#include <unistd.h>
#include "rt.h"
#include "cocoa.h"
#include "game.h"

void win32_init(int argc, char **argv);
int rt_guest_strip_claimed(void);              // rt.c (ios/patches/framework/0001-ios-claim-guest-strip.patch)
UIViewController *cocoa_ios_root(void);
void cocoa_ios_start(void);

// The game restarts itself through CreateProcess to switch renderer or mode; an iOS app cannot start another
// copy of itself.
int rt_relaunch(int nargs, char **args) {
    (void)args;
    rt_log("[boot] relaunch requested (%d game args): not possible on iOS\n", nargs);
    return 0;
}

static char g_exe[PATH_MAX], g_dir[PATH_MAX];
static int g_argc; static char **g_argv;

static void *game_thread(void *arg) {
    (void)arg;
    pthread_setname_np("Eternal main");
    rt_init();
    char **gargv = g_argv; int gargc = g_argc;
    if (rt_game.extra_args) {
        int ne = 0; while (rt_game.extra_args[ne]) ne++;
        char **v = calloc((size_t)(gargc + ne + 1), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        for (int i = 0; i < ne; i++) v[gargc++] = (char *)rt_game.extra_args[i];
        gargv = v;
    }
    // RT_GAME_ARGS (devicectl --environment-variables): more of the game's command line, split at spaces ("+cvar value ...")
    const char *ea = getenv("RT_GAME_ARGS");
    if (ea && *ea) {
        char *dup = strdup(ea); int ne = 1; for (char *p = dup; *p; p++) ne += *p == ' ';
        char **v = calloc((size_t)(gargc + ne + 1), sizeof *v);
        memcpy(v, gargv, (size_t)gargc * sizeof *v);
        for (char *tok = strtok(dup, " "); tok; tok = strtok(NULL, " ")) v[gargc++] = tok;
        gargv = v;
        rt_log("[boot] extra game arguments: %s\n", ea);
    }
    rt_log("[boot] game folder %s\n", g_dir);
    rt_load_image(g_exe);
    if (chdir(g_dir)) { perror(g_dir); return NULL; }
    win32_init(gargc, gargv);
    CPU *c = cpu_new(8u << 20);
    rt_set_cur(c);
    rt_log("[boot] image at 0x%llx, entry 0x%llx, %d functions\n", (unsigned long long)gimage_base, (unsigned long long)gentry, ngfuncs);
    uint64_t r = guest_call(c, gentry, 0, NULL);
    rt_log("[boot] entry returned %llu\n", (unsigned long long)r);
    exit(0);
}



// Resident+swapped (dirty) memory by VM tag, largest first: what is growing.
void rt_ios_vm_stats(int *n, unsigned long long *bytes);
static void vm_tag_summary(char *out, size_t n) {
    static uint64_t bytes[256]; memset(bytes, 0, sizeof bytes);
    vm_address_t a = 0; natural_t depth = 0;
    for (;;) {
        vm_size_t sz = 0; vm_region_submap_info_data_64_t info; mach_msg_type_number_t c = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&info, &c) != KERN_SUCCESS) break;
        if (info.is_submap) { depth++; continue; }
        bytes[info.user_tag & 255] += (uint64_t)(info.pages_dirtied + info.pages_swapped_out) * vm_page_size;
        a += sz;
    }
    int o = snprintf(out, n, "[vmtags]");
    for (int k = 0; k < 5; k++) {
        int best = -1; for (int t = 0; t < 256; t++) if (bytes[t] > (best < 0 ? 64u << 20 : bytes[best])) best = t;
        if (best < 0) break;
        o += snprintf(out + o, n - (size_t)o, " tag%d=%.0fMB", best, bytes[best] / 1048576.0); bytes[best] = 0;
    }
}

// Histogram of the live malloc blocks by size class (diagnosing the growth of "malloc in use"): [mem] lines.
static struct { unsigned long n, bytes; } g_hist[40];
static kern_return_t hist_reader(task_t t, vm_address_t a, vm_size_t sz, void **p) { (void)t; (void)sz; *p = (void *)a; return KERN_SUCCESS; }
static void hist_recorder(task_t t, void *ctx, unsigned type, vm_range_t *r, unsigned n) {
    (void)t; (void)ctx; (void)type;
    for (unsigned i = 0; i < n; i++) { int b = 64 - __builtin_clzll(r[i].size | 1); g_hist[b].n++; g_hist[b].bytes += r[i].size; }
}
static void malloc_histogram(void) {
    memset(g_hist, 0, sizeof g_hist);
    vm_address_t *zones; unsigned nz;
    if (malloc_get_all_zones(mach_task_self(), hist_reader, &zones, &nz)) return;
    for (unsigned i = 0; i < nz; i++) { malloc_zone_t *z = (malloc_zone_t *)zones[i]; if (z->introspect && z->introspect->enumerator) z->introspect->enumerator(mach_task_self(), NULL, MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)z, hist_reader, hist_recorder); }
    char l[600]; int o = snprintf(l, sizeof l, "[mem] blocks by size (<2^k bytes: count/MB):");
    for (int pass = 0; pass < 6; pass++) { int best = -1; for (int k = 0; k < 40; k++) if (g_hist[k].bytes && (best < 0 || g_hist[k].bytes > g_hist[best].bytes)) best = k;
        if (best < 0) break; o += snprintf(l + o, sizeof l - (size_t)o, " 2^%d: %lu/%luMB", best, g_hist[best].n, g_hist[best].bytes >> 20); g_hist[best].bytes = 0; }
    rt_log("%s\n", l);
}
// Performance log (every 5 s into the log, with RT_FPS): CPU use per thread, to see what limits the frame rate.
#include <mach/mach.h>
#include <os/proc.h>
static void *perf_thread(void *arg) {
    pthread_setname_np("perf monitor");
    for (;;) {
        sleep(5);
        thread_act_array_t th; mach_msg_type_number_t n = 0;
        if (task_threads(mach_task_self(), &th, &n)) continue;
        char line[1024]; int o = snprintf(line, sizeof line, "[perf]");
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
            if (thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &c)) continue;
            double cpu = bi.cpu_usage / 10.0;
            if (cpu < 3.0) continue;
            char name[64] = "?"; pthread_t pt = pthread_from_mach_thread_np(th[i]);
            if (pt) pthread_getname_np(pt, name, sizeof name);
            if (o < 900) o += snprintf(line + o, sizeof line - (size_t)o, " %s=%.0f%%", name[0] ? name : "?", cpu);
        }
        for (mach_msg_type_number_t i = 0; i < n; i++) mach_port_deallocate(mach_task_self(), th[i]);
        vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
        { task_vm_info_data_t vi; mach_msg_type_number_t vc = TASK_VM_INFO_COUNT;
          if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vc) == KERN_SUCCESS)
              o += snprintf(line + o, sizeof line - (size_t)o, " | footprint=%.0fMB avail=%.0fMB", vi.phys_footprint / 1048576.0, os_proc_available_memory() / 1048576.0); }
        NSProcessInfo *pi = NSProcessInfo.processInfo;
        o += snprintf(line + o, sizeof line - (size_t)o, " | lowPower=%d thermal=%ld", pi.lowPowerModeEnabled, (long)pi.thermalState);
        { extern double cocoa_dl_interval_ms; extern int cocoa_dl_count;
          if (cocoa_dl_count) { o += snprintf(line + o, sizeof line - (size_t)o, " displayLink=%.2fms", cocoa_dl_interval_ms / cocoa_dl_count); cocoa_dl_interval_ms = 0; cocoa_dl_count = 0; } }
        rt_log("%s\n", line);
        { static int tick; if (++tick % 6 == 0) { int rn; unsigned long long rb; rt_ios_vm_stats(&rn, &rb); rt_log("[vm] guest regions=%d (limit 65536) mapped=%lluMB\n", rn, rb >> 20); char vl[400]; vm_tag_summary(vl, sizeof vl); rt_log("%s\n", vl);
            { extern uint64_t rn_gpu_allocated_bytes(void); malloc_statistics_t ms; malloc_zone_statistics(NULL, &ms);
              { extern void rt_mem_sampler_report(void); rt_mem_sampler_report(); } malloc_histogram(); rt_log("[mem] metal allocated=%lluMB malloc in use=%luMB (%u blocks), reserved=%luMB\n", rn_gpu_allocated_bytes() >> 20, ms.size_in_use >> 20, ms.blocks_in_use, ms.size_allocated >> 20); } } }
    }
    return NULL;
}

static void start_game(void) {
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setstacksize(&at, 64u << 20);
    pthread_t t;
    pthread_t pm; pthread_create(&pm, NULL, perf_thread, NULL); pthread_detach(pm);
    if (pthread_create(&t, &at, game_thread, NULL)) rt_log("[boot] cannot start the game thread\n");
    pthread_detach(t);
}

static void fatal(UIViewController *root, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Quit" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { exit(0); }]];
    [root presentViewController:a animated:YES completion:nil];
}

static int is_game_dir(const char *d) {
    char p[PATH_MAX];
    snprintf(p, sizeof p, "%s/%s", d, rt_game.exe);
    return access(p, R_OK) == 0;
}

@interface RTSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(strong) UIWindow *window;
@end
@interface RTiOSDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation RTiOSDelegate
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:s.role];
    c.delegateClass = [RTSceneDelegate class];
    return c;
}
- (UIInterfaceOrientationMask)application:(UIApplication *)a supportedInterfaceOrientationsForWindow:(UIWindow *)w { return UIInterfaceOrientationMaskLandscape; }
@end
@implementation RTSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
    UIApplication *app = UIApplication.sharedApplication;
    static int started; if (started++) return;
    setvbuf(stderr, NULL, _IONBF, 0);
    { NSString *d0 = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; NSString *lf = [d0 stringByAppendingPathComponent:@"DOOMEternal-recomp.log"];
      // keep the earlier sessions: relaunching after a crash must not erase its log (.prev is the last one, .prev2/3 before it)
      for (int k = 3; k >= 1; k--) {
          NSString *from = k == 1 ? lf : [d0 stringByAppendingPathComponent:k == 2 ? @"DOOMEternal-recomp.prev.log" : @"DOOMEternal-recomp.prev2.log"];
          NSString *to = [d0 stringByAppendingPathComponent:k == 1 ? @"DOOMEternal-recomp.prev.log" : [NSString stringWithFormat:@"DOOMEternal-recomp.prev%d.log", k]];
          rename(from.fileSystemRepresentation, to.fileSystemRepresentation);
      }
      freopen(lf.fileSystemRepresentation, "w", stderr); setvbuf(stderr, NULL, _IONBF, 0); fprintf(stderr, "[boot] launched, strip claimed: %d\n", rt_guest_strip_claimed()); }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (getenv("RT_LOG_FILE")) freopen([docs stringByAppendingPathComponent:@"DOOMEternal-recomp.log"].fileSystemRepresentation, "w", stderr);
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *root = cocoa_ios_root();
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];
    cocoa_ios_start();
    app.idleTimerDisabled = YES;
    // Skip the online login (Bethesda/Steam): its failures cost ~30 s at startup. DOOM_ONLINE_LOGIN=1 turns it back on.
    setenv("RT_FPS", "1", 0);
    if (!getenv("DOOM_ONLINE_LOGIN")) setenv("RT_NO_HTTP", "1", 0);

    AVAudioSession *as = AVAudioSession.sharedInstance;
    [as setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:nil];
    [as setPreferredSampleRate:48000 error:nil];
    [as setActive:YES error:nil];

    if (!rt_guest_strip_claimed()) {
        rt_log("[boot] the guest address range 0x140000000 was not available in this launch\n");
        dispatch_async(dispatch_get_main_queue(), ^{
            fatal(root, @"Couldn't reserve memory",
                  @"iOS placed something in the address range the game needs. This happens on some launches. Quit and open the app again.");
        });
        return;
    }
    const char *env = rt_game_env("GAME_DIR");
    snprintf(g_dir, sizeof g_dir, "%s", env && *env ? env : [docs stringByAppendingPathComponent:@"DOOMEternal"].fileSystemRepresentation);
    if (!is_game_dir(g_dir)) {
        NSString *msg = [NSString stringWithFormat:@"Copy your DOOM Eternal game folder (the one containing %s) to the app's Documents/DOOMEternal folder (Finder > this iPhone > Files, or devicectl device copy to), then reopen the app.", rt_game.exe];
        dispatch_async(dispatch_get_main_queue(), ^{ fatal(root, @"Game files not found", msg); });
        return;
    }
    snprintf(g_exe, sizeof g_exe, "%s/%s", g_dir, rt_game.exe);
    static char *argv0[] = { "DOOMEternal", NULL };
    g_argc = 1; g_argv = argv0;
    start_game();
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([RTiOSDelegate class])); }
}
