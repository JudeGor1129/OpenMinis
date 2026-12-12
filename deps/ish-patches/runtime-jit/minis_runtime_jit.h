#ifndef MINIS_RUNTIME_JIT_H
#define MINIS_RUNTIME_JIT_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
enum minis_jit_state {
    MINIS_JIT_NOT_STARTED = 0,
    MINIS_JIT_DISABLED = 1,
    MINIS_JIT_BUILD_DISABLED = 2,
    MINIS_JIT_PERMISSION_DENIED = 3,
    MINIS_JIT_STARTING = 4,
    MINIS_JIT_UNAVAILABLE = 5,
    MINIS_JIT_READY = 6,
    MINIS_JIT_ENV_DISABLED = 7,
};
struct minis_jit_status {
    uint32_t version, compiled, requested, permitted, initialized, state;
    uint64_t generated_segments, code_bytes;
};
// Inputs must be 0/1. 0=updated before init; -1=invalid; -2=init started.
// Defaults 0/0. Launch-only; never initializes/maps or resets pthread_once.
int minis_jit_configure(int requested, int permitted);
// NULL allowed. Thread-safe and side-effect-free: never initializes/maps.
// READY/counters do NOT prove execution. code_bytes is used region capacity
// (including padding/stub), NOT physical RAM or just installed code size.
void minis_jit_get_status(struct minis_jit_status *status);
#ifdef __cplusplus
}
#endif
#endif
