// Host-only gate fixture: exact production include; map callbacks never execute code.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <limits.h>
static _Atomic uint64_t st_segments;
static _Atomic size_t region_used;
static bool env_off(const char *name) {
    const char *v = getenv(name);
    return v && (!strcmp(v, "0") || !strcmp(v, "off"));
}
#include "minis_runtime_jit.inc"
static int maps;
static bool good_map(void) { maps++; return true; }
static bool bad_map(void) { maps++; return false; }
static pthread_mutex_t map_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t map_cond = PTHREAD_COND_INITIALIZER;
static bool entered, resume_map;
static bool blocked_map(void) {
    pthread_mutex_lock(&map_lock);
    entered = true; pthread_cond_broadcast(&map_cond);
    while (!resume_map) pthread_cond_wait(&map_cond, &map_lock);
    pthread_mutex_unlock(&map_lock);
    maps++; return true;
}
static void *start_thread(void *unused) {
    (void)unused;
    assert(minis_jit_start_region(blocked_map));
    minis_jit_finish_region(true);
    return NULL;
}
static void *read_thread(void *unused) {
    (void)unused;
    for (int i = 0; i < 5000; i++) {
        struct minis_jit_status s;
        minis_jit_get_status(&s);
        assert(s.version == 1 && s.requested == 1 && s.permitted == 1);
        assert(s.initialized && s.state == MINIS_JIT_STARTING);
        assert(minis_jit_configure(0, 0) == -2);
    }
    return NULL;
}
int main(int argc, char **argv) {
    assert(argc == 2);
    const char *mode = argv[1];
    unsetenv("ISH_JIT"); unsetenv("ISH_JIT_AOT_ONLY");
    struct minis_jit_status s;
    minis_jit_get_status(NULL);
    minis_jit_get_status(&s);
    assert(s.version == 1 && s.compiled == MINIS_JIT_COMPILED);
    assert(!s.initialized && !s.requested && !s.permitted && s.state == MINIS_JIT_NOT_STARTED);
    assert(!s.generated_segments && !s.code_bytes && maps == 0);
    assert(minis_jit_configure(-1, 0) == -1);
    assert(minis_jit_configure(0, 2) == -1);
    if (!strcmp(mode, "default")) { /* defaults must not map */ }
    else if (!strcmp(mode, "denied")) assert(minis_jit_configure(1, 0) == 0);
    else {
        assert(minis_jit_configure(0, 1) == 0);
        assert(minis_jit_configure(1, 1) == 0);
    }
    if (!strcmp(mode, "env-off")) setenv("ISH_JIT", "off", 1);
    if (!strcmp(mode, "env-zero")) setenv("ISH_JIT", "0", 1);
    if (!strcmp(mode, "aot")) setenv("ISH_JIT_AOT_ONLY", "1", 1);
    minis_jit_get_status(&s); assert(!s.initialized && maps == 0);
    if (!strcmp(mode, "race")) {
#if MINIS_JIT_COMPILED
        pthread_t boot, readers[4];
        assert(pthread_create(&boot, NULL, start_thread, NULL) == 0);
        pthread_mutex_lock(&map_lock);
        while (!entered) pthread_cond_wait(&map_cond, &map_lock);
        pthread_mutex_unlock(&map_lock);
        for (int i=0;i<4;i++) assert(pthread_create(&readers[i], NULL, read_thread, NULL)==0);
        for (int i=0;i<4;i++) assert(pthread_join(readers[i], NULL)==0);
        pthread_mutex_lock(&map_lock); resume_map = true; pthread_cond_broadcast(&map_cond); pthread_mutex_unlock(&map_lock);
        assert(pthread_join(boot, NULL)==0);
#else
        (void)start_thread; (void)read_thread;
        assert(!minis_jit_start_region(good_map));
#endif
    } else {
        bool mapped = minis_jit_start_region(!strcmp(mode, "failed") ? bad_map : good_map);
        minis_jit_get_status(&s);
        if (mapped) { assert(s.state == MINIS_JIT_STARTING); minis_jit_finish_region(true); }
    }
    minis_jit_get_status(&s);
    uint32_t expected;
    if (!MINIS_JIT_COMPILED) expected = MINIS_JIT_BUILD_DISABLED;
    else if (!strcmp(mode, "default")) expected = MINIS_JIT_DISABLED;
    else if (!strcmp(mode, "denied")) expected = MINIS_JIT_PERMISSION_DENIED;
    else if (!strcmp(mode, "env-off") || !strcmp(mode, "env-zero") || !strcmp(mode, "aot")) expected = MINIS_JIT_ENV_DISABLED;
    else if (!strcmp(mode, "failed")) expected = MINIS_JIT_UNAVAILABLE;
    else expected = MINIS_JIT_READY;
    assert(s.initialized && s.state == expected);
    assert(maps == (expected == MINIS_JIT_READY || expected == MINIS_JIT_UNAVAILABLE));
    assert(minis_jit_configure(0, 0) == -2);
    assert(!minis_jit_start_region(good_map));
    if (expected == MINIS_JIT_READY) { atomic_store(&st_segments, 4); atomic_store(&region_used, 192); }
    minis_jit_get_status(&s);
    assert(s.generated_segments == (expected == MINIS_JIT_READY ? 4u : 0u));
    assert(s.code_bytes == (expected == MINIS_JIT_READY ? 192u : 0u));
    printf("PASS compiled=%d scenario=%s\n", MINIS_JIT_COMPILED, mode);
    return 0;
}
