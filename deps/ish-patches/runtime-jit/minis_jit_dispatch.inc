/* Included in asbestos.c, in emitting builds only. The arena is shared by all
 * address spaces. A local jetsam lock alone cannot make an address reusable.
 * No generated code or assembly sees the wrapper's private tail. */
struct minis_jit_space {
    struct asbestos base;
    struct minis_jit_space *next;
};
static struct minis_jit_space *minis_spaces;
static pthread_mutex_t minis_dispatch_lock = PTHREAD_MUTEX_INITIALIZER;
static size_t minis_running;
static uint64_t minis_epoch = 1;
extern bool minis_jit_recycle_pending(void);
extern void minis_jit_recycle_commit(void);
static void minis_drop_blocks(struct asbestos *asbestos);

static void minis_space_register(struct minis_jit_space *space) {
    pthread_mutex_lock(&minis_dispatch_lock);
    space->next = minis_spaces;
    minis_spaces = space;
    pthread_mutex_unlock(&minis_dispatch_lock);
}

/* Keep the list locked through the last unlink. In non-PIC mode an unlink
 * actually writes an instruction, so removing the space first is unsafe. */
static void minis_space_destroy(struct asbestos *a) {
    pthread_mutex_lock(&minis_dispatch_lock);
    struct minis_jit_space **link = &minis_spaces;
    while (*link && &(*link)->base != a)
        link = &(*link)->next;
    if (!*link) __builtin_trap();
    minis_drop_blocks(a);
    *link = (*link)->next;
    pthread_mutex_unlock(&minis_dispatch_lock);
}

/* Only the last reader runs the sweep. All compilation, reuse, chaining,
 * signal return, nested prebuilt calls and jetsam cleanup are inside a pass.
 * External invalidation is serialized separately by each space's own lock.
 * Never hold two space locks, and never acquire a guest mm lock here. */
static void minis_sweep_locked(void) {
    if (minis_running || !minis_jit_recycle_pending()) return;
    for (struct minis_jit_space *s = minis_spaces; s; s = s->next) {
        struct asbestos *a = &s->base;
        lock(&a->lock);
        minis_drop_blocks(a);
        ++a->invalidate_gen;
        unlock(&a->lock);
    }
    minis_jit_recycle_commit();
    ++minis_epoch;
}

static void minis_dispatch_enter(struct tlb *tlb) {
    pthread_mutex_lock(&minis_dispatch_lock);
    /* A prebuilt callback may be waiting for a different guest thread. Give
     * current readers a chance to drain but never wait indefinitely for one
     * while holding a guest memory read lock. A missed sweep stays pending. */
    for (unsigned n = 0; n < 8 && minis_running && minis_jit_recycle_pending(); n++) {
        pthread_mutex_unlock(&minis_dispatch_lock);
        const struct timespec pause = {0, 50000};
        nanosleep(&pause, NULL);
        pthread_mutex_lock(&minis_dispatch_lock);
    }
    minis_sweep_locked();
    ++minis_running;
    uint64_t epoch = minis_epoch;
    pthread_mutex_unlock(&minis_dispatch_lock);
    /* A sleeping thread's frame persists across syscalls. Clear it BEFORE
     * single-step or normal dispatch can consume a retired pointer. */
    if (tlb->minis_arena_epoch != epoch) {
        tlb->minis_arena_epoch = epoch;
        memset(tlb->block_cache, 0, sizeof(tlb->block_cache));
        if (tlb->frame) {
            tlb->frame->last_block = NULL;
            tlb->frame->fault_stream = 0;
            memset(tlb->frame->ret_cache, 0, sizeof(tlb->frame->ret_cache));
        }
        /* Leave block_cache_gen to the existing dispatch invalidation check.
         * An intervening mm invalidation must never be acknowledged early. */
    }
}

static void minis_dispatch_leave(void *unused) {
    (void) unused;
    pthread_mutex_lock(&minis_dispatch_lock);
    if (!minis_running) __builtin_trap();
    --minis_running;
    minis_sweep_locked();
    pthread_mutex_unlock(&minis_dispatch_lock);
}
