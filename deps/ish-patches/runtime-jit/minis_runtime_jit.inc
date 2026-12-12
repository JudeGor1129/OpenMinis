/* Included by pinned jit.c after its atomics/options, not a second library.
 * The mutex linearizes configure/getter/freeze/publication. pthread_once in
 * jit.c remains the only initializer; this helper defensively refuses reentry.
 * Tests include this exact asset with fake mapping callbacks, never native code.
 */
#include "minis_runtime_jit.h"

#ifdef ISH_JIT_NO_EMIT
#define MINIS_JIT_COMPILED 0
#else
#define MINIS_JIT_COMPILED 1
#endif

static pthread_mutex_t minis_jit_lock = PTHREAD_MUTEX_INITIALIZER;
static struct minis_jit_status minis_jit_status = {
    .version = 1, .compiled = MINIS_JIT_COMPILED,
    .state = MINIS_JIT_NOT_STARTED,
};
// Written by the once initializer before mapping; only it reads this value.
static bool minis_jit_ish_disabled;

int minis_jit_configure(int requested, int permitted) {
    if ((requested != 0 && requested != 1) || (permitted != 0 && permitted != 1))
        return -1;
    pthread_mutex_lock(&minis_jit_lock);
    int result = 0;
    if (minis_jit_status.initialized) {
        result = -2;
    } else {
        minis_jit_status.requested = (uint32_t) requested;
        minis_jit_status.permitted = (uint32_t) permitted;
    }
    pthread_mutex_unlock(&minis_jit_lock);
    return result;
}

void minis_jit_get_status(struct minis_jit_status *status) {
    if (!status)
        return;
    pthread_mutex_lock(&minis_jit_lock);
    *status = minis_jit_status;
    // st_segments is incremented only by jit_segment_installed, which is
    // reached from jit_native, never aot_install or registry reuse.
    status->generated_segments = atomic_load_explicit(&st_segments, memory_order_relaxed);
    // Bounded allocator's reserved bytes, including padding/exit stub/holes.
    status->code_bytes = atomic_load_explicit(&region_used, memory_order_relaxed);
    pthread_mutex_unlock(&minis_jit_lock);
}

static void minis_jit_finish_region(bool success) {
    pthread_mutex_lock(&minis_jit_lock);
    if (minis_jit_status.state == MINIS_JIT_STARTING)
        minis_jit_status.state = success ? MINIS_JIT_READY : MINIS_JIT_UNAVAILABLE;
    pthread_mutex_unlock(&minis_jit_lock);
}

static bool minis_jit_start_region(bool (*map_region)(void)) {
    pthread_mutex_lock(&minis_jit_lock);
    if (minis_jit_status.initialized) {
        pthread_mutex_unlock(&minis_jit_lock);
        return false;
    }
    // Freeze BEFORE evaluating the environment or doing any mapping.
    minis_jit_status.initialized = 1;
    minis_jit_ish_disabled = env_off("ISH_JIT");
    const char *ao = getenv("ISH_JIT_AOT_ONLY");
    bool env_disabled = minis_jit_ish_disabled || (ao && ao[0] == '1');
    uint32_t state;
    if (!MINIS_JIT_COMPILED)
        state = MINIS_JIT_BUILD_DISABLED;
    else if (!minis_jit_status.requested)
        state = MINIS_JIT_DISABLED;
    else if (!minis_jit_status.permitted)
        state = MINIS_JIT_PERMISSION_DENIED;
    else if (env_disabled)
        state = MINIS_JIT_ENV_DISABLED;
    else
        state = MINIS_JIT_STARTING;
    minis_jit_status.state = state;
    pthread_mutex_unlock(&minis_jit_lock);
#ifndef ISH_JIT_NO_EMIT
    if (state == MINIS_JIT_STARTING) {
        bool mapped = map_region && map_region();
        if (!mapped)
            minis_jit_finish_region(false);
        // Success is NOT READY yet: the exit stub/initializer must succeed.
        return mapped;
    }
#else
    (void) map_region; // Compiled-out branch has no mapping call at all.
#endif
    return false;
}
