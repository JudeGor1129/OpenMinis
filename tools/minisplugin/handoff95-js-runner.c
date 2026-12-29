#include "MPIsolate.h"
#include <stdio.h>

static int read_text(const char *path, char *buffer, size_t capacity) {
    FILE *file = fopen(path, "rb");
    if (!file) return -1;
    size_t size = fread(buffer, 1, capacity - 1, file);
    int failed = ferror(file);
    fclose(file);
    if (failed) return -1;
    buffer[size] = '\0';
    return (int)size;
}

int main(int argc, char **argv) {
    if (argc != 3) return 64;
    char script[16384], payload[16384], output[4096];
    int line = 0;
    if (read_text(argv[1], script, sizeof(script)) < 0 ||
        read_text(argv[2], payload, sizeof(payload)) < 0) return 66;
    int count = MPIsolateRunDetailed(script, payload, output, &line);
    if (count < 0) {
        fprintf(stderr, "JavaScript failed: %d at line %d\n", count, line);
        return 70;
    }
    if (fwrite(output, 1, (size_t)count, stdout) != (size_t)count) return 74;
    return 0;
}
