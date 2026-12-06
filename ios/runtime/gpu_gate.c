// iOS does not let a backgrounded (or about to be) app use the GPU: work submitted then makes the GPU report an error and
// the device is lost. cocoa_ios.m pauses submission while the app is not active (rt_ios_gpu_pause); the renderer's command
// buffer commit (rn_mtl.m) waits here until the app is back.
#include <pthread.h>
void rt_log(const char *fmt, ...);
static pthread_mutex_t gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate_cv = PTHREAD_COND_INITIALIZER;
static int gate_paused;
void rt_ios_gpu_pause(int paused) {
    pthread_mutex_lock(&gate_mu); gate_paused = paused; pthread_cond_broadcast(&gate_cv); pthread_mutex_unlock(&gate_mu);
    rt_log("[gpu] submission %s\n", paused ? "paused (app inactive)" : "resumed");
}
void rn_ios_gate_wait(void) {
    pthread_mutex_lock(&gate_mu);
    while (gate_paused) pthread_cond_wait(&gate_cv, &gate_mu);
    pthread_mutex_unlock(&gate_mu);
}
