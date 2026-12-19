#ifndef MINIS_ISH_SHELL_OUTPUT_WINDOW_H
#define MINIS_ISH_SHELL_OUTPUT_WINDOW_H

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// One per pipe. Starts empty, grows with actual output and never exceeds
// 32 KiB. After overflow the first half is immutable and the second half
// is a circular window, in UTF-8 bytes.
enum { ISHOutputHalf = 16 * 1024, ISHOutputLimit = 2 * ISHOutputHalf };
typedef struct {
    uint8_t *bytes;
    size_t allocated;
    size_t length;
    size_t nextTail;
    uint64_t seen;
    bool allocationFailed;
} ISHShellOutputWindow;

static inline void ISHOutputAppend(ISHShellOutputWindow *w, const uint8_t *src, size_t n) {
    w->seen = n > UINT64_MAX - w->seen ? UINT64_MAX : w->seen + n;
    if (!n || w->allocationFailed) return;

    size_t contiguous = ISHOutputLimit - w->length;
    if (contiguous > n) contiguous = n;
    size_t desired = w->length + contiguous;
    if (desired > w->allocated) {
        size_t capacity = w->allocated ? w->allocated : 256;
        while (capacity < desired) capacity *= 2;
        uint8_t *storage = realloc(w->bytes, capacity);
        if (!storage) { w->allocationFailed = true; return; }
        w->bytes = storage;
        w->allocated = capacity;
    }
    if (contiguous) {
        memcpy(w->bytes + w->length, src, contiguous);
        w->length += contiguous;
        src += contiguous;
        n -= contiguous;
    }
    if (n >= ISHOutputHalf) {
        memcpy(w->bytes + ISHOutputHalf, src + n - ISHOutputHalf, ISHOutputHalf);
        w->nextTail = 0;
    } else if (n) {
        size_t first = ISHOutputHalf - w->nextTail;
        if (first > n) first = n;
        memcpy(w->bytes + ISHOutputHalf + w->nextTail, src, first);
        memcpy(w->bytes + ISHOutputHalf, src + first, n - first);
        w->nextTail = (w->nextTail + n) % ISHOutputHalf;
    }
}

static inline bool ISHOutputIsTruncated(const ISHShellOutputWindow *w) {
    return w->seen > w->length;
}

// Only called for a full window. 'nextTail' is both the overwrite cursor
// and the start of the oldest byte when the ring is traversed in order.
static inline void ISHOutputCopyTail(const ISHShellOutputWindow *w, uint8_t *tail) {
    size_t first = ISHOutputHalf - w->nextTail;
    memcpy(tail, w->bytes + ISHOutputHalf + w->nextTail, first);
    memcpy(tail + first, w->bytes + ISHOutputHalf, w->nextTail);
}

#endif
