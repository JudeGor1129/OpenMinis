// Read-only eligibility preflight; not proof of executable memory or execution.
// ABI/constants verified against apple-oss-distributions/xnu tag xnu-8019.61.5:
// bsd/sys/codesign.h (csops, CS_OPS_STATUS=0), osfmk/kern/cs_blobs.h (CS_DEBUGGED).
// Conservative experiment: do not infer permission from TrollStore, UID or path.
#ifndef MINIS_RUNTIME_JIT_PERMISSION_H
#define MINIS_RUNTIME_JIT_PERMISSION_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef int (*MinisCSOpsStatusFunction)(pid_t, unsigned int, void *, size_t);
static inline bool MinisRuntimeJITMayMap(MinisCSOpsStatusFunction query, pid_t hostPID) {
    if (!query || hostPID <= 0) return false;
    uint32_t flags = 0;
    if (query(hostPID, 0u /* CS_OPS_STATUS */, &flags, sizeof(flags)) != 0) return false;
    return (flags & UINT32_C(0x10000000) /* CS_DEBUGGED */) != 0;
}
#endif
