#include <assert.h>
#include <stdio.h>
#include "ISHShellOutputWindow.h"

static uint8_t fixture[ISHOutputLimit * 4 + 101];

static void verify(size_t n, size_t step) {
    ISHShellOutputWindow w = {0};
    for (size_t start = 0; start < n;) {
        size_t take = n - start < step ? n - start : step;
        ISHOutputAppend(&w, fixture + start, take);
        start += take;
        assert(w.seen == start && w.length <= w.allocated && w.allocated <= ISHOutputLimit);
    }
    assert(w.seen == n);
    assert(ISHOutputIsTruncated(&w) == (n > ISHOutputLimit));
    assert(w.length == (n <= ISHOutputLimit ? n : ISHOutputLimit));
    if (n && n <= ISHOutputLimit) assert(!memcmp(w.bytes, fixture, n));
    if (n > ISHOutputLimit) {
        uint8_t tail[ISHOutputHalf];
        ISHOutputCopyTail(&w, tail);
        assert(!memcmp(w.bytes, fixture, ISHOutputHalf));
        assert(!memcmp(tail, fixture + n - sizeof(tail), sizeof(tail)));
    }
    free(w.bytes);
}

int main(void) {
    uint32_t seed = 99;
    for (size_t i = 0; i < sizeof(fixture); ++i) {
        seed = seed * 1664525u + 1013904223u;
        fixture[i] = (uint8_t)(seed >> 24);
    }
    size_t sizes[] = {0, 1, 255, 256, 257, ISHOutputHalf - 1, ISHOutputHalf,
                      ISHOutputLimit - 1, ISHOutputLimit, ISHOutputLimit + 1,
                      ISHOutputLimit + ISHOutputHalf, sizeof(fixture)};
    size_t strides[] = {1, 7, 255, 1024, 4096, 8193, ISHOutputHalf, sizeof(fixture)};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(*sizes); ++i)
        for (size_t j = 0; j < sizeof(strides) / sizeof(*strides); ++j)
            verify(sizes[i], strides[j]);
    puts("PASS: 96 chunking, growth, exact-cutoff and ring-wrap cases");

    ISHShellOutputWindow w = {0};
    // Exercise >32 MiB without building a large input (reused fixed chunk).
    for (size_t i = 0; i < 257; ++i) ISHOutputAppend(&w, fixture, sizeof(fixture));
    assert(w.seen == 257 * sizeof(fixture) && w.allocated == ISHOutputLimit);
    assert(!memcmp(w.bytes, fixture, ISHOutputHalf));
    uint8_t tail[ISHOutputHalf];
    ISHOutputCopyTail(&w, tail);
    assert(!memcmp(tail, fixture + sizeof(fixture) - sizeof(tail), sizeof(tail)));
    free(w.bytes);
    puts("PASS: >32 MiB captured into a 32 KiB allocation");

    // Failed allocation path must report clipping and never modify memory.
    ISHShellOutputWindow failed = {.allocationFailed = true, .seen = UINT64_MAX - 1};
    ISHOutputAppend(&failed, fixture, 4);
    assert(failed.seen == UINT64_MAX && !failed.bytes && ISHOutputIsTruncated(&failed));
    puts("PASS: saturation and failure state");
}
