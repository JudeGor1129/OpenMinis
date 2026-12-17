/* Included after the code-map definitions in guest-arm64/jit.c. The only
 * caller of commit owns the global dispatch mutex with no active passes.
 * Keep the recorder's whole-run contract: it reports incomplete recordings
 * if full, and never silently discards a prefix of the recorded program. */
static size_t minis_stub_end;
static _Atomic uint64_t minis_restarts;
static _Atomic bool minis_recyclable;

static void minis_remember_stubs(void) {
    minis_stub_end = atomic_load_explicit(&region_used, memory_order_relaxed);
    if (region && !rec_file && !aot_only && minis_stub_end && minis_stub_end < REGION_SIZE)
        atomic_store_explicit(&minis_recyclable, true, memory_order_release);
}

bool minis_jit_recycle_pending(void) {
    return atomic_load_explicit(&region_full, memory_order_relaxed) &&
        atomic_load_explicit(&minis_recyclable, memory_order_acquire);
}

void minis_jit_recycle_commit(void) {
    /* No live block, including jetsam, may still refer to a slot or a
     * writable link here. reg_install would otherwise reintroduce old PCs. */
    pthread_mutex_lock(&reg_lock);
    for (unsigned k = 0; reg_table && k < REG_BUCKETS; ++k) {
        struct reg_entry *r = reg_table[k];
        reg_table[k] = NULL;
        while (r) {
            struct reg_entry *next = r->next;
            /* rec_file is disabled, so segments own no recording objects. */
            free(r->seg);
            free(r);
            r = next;
        }
    }
    if (mod_next_cap)
        memset(mod_next_idx, 0, sizeof(*mod_next_idx) * mod_next_cap);
    /* Immutable image indexes, hit counters and the module identity table
     * contain no runtime PCs. Keep them for subsequent AOT lookups. */
    pthread_mutex_unlock(&reg_lock);
    pthread_mutex_lock(&cm_lock);
    cm_nsegs = 0;
    pthread_mutex_unlock(&cm_lock);
    pthread_mutex_lock(&loopmap_lock);
    nloopmaps = 0;
    pthread_mutex_unlock(&loopmap_lock);

    /* Preserve exit and shared stubs. Clear every reusable byte through
     * the write view, then invalidate the execute view before publication. */
    size_t length = REGION_SIZE - minis_stub_end;
    jit_write_begin();
    memset(region + minis_stub_end + rw_delta, 0, length);
    sys_icache_invalidate(region + minis_stub_end, length);
    jit_exec_ready();
    atomic_store_explicit(&region_used, minis_stub_end, memory_order_relaxed);
    atomic_fetch_add_explicit(&minis_restarts, 1, memory_order_relaxed);
    atomic_store_explicit(&region_full, false, memory_order_release);
}
