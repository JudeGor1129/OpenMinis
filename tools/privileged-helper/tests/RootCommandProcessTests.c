#define _XOPEN_SOURCE 700
#define _POSIX_C_SOURCE 200809L
#include "RootCommandProcess.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const char *selfPath;
static int childMode(const char *mode) {
    if (!strcmp(mode, "output")) {
        write(1, "abc", 3); write(2, "ERR!", 4); return 7;
    }
    if (!strcmp(mode, "large")) {
        char buffer[4096]; memset(buffer, 'A', sizeof buffer);
        for (int i = 0; i < 40; i++) if (write(1, buffer, sizeof buffer) < 0) return 9;
        return 0;
    }
    if (!strcmp(mode, "env")) {
        const char *path = getenv("PATH");
        const char *tmp = getenv("TMPDIR");
        char output[8192];
        int length = snprintf(output, sizeof output, "PATH=%s\nTMPDIR=%s\n", path ? path : "", tmp ? tmp : "");
        if (length < 0 || (size_t)length >= sizeof output) return 10;
        return write(1, output, (size_t)length) == length ? 0 : 11;
    }
    if (!strcmp(mode, "wait")) for (;;) pause();
    if (!strcmp(mode, "descendant")) {
        pid_t child = fork(); if (child < 0) return 8;
        if (!child) for (;;) pause();
        return 0;
    }
    return 99;
}
static void *revokeLater(void *opaque) {
    struct timespec delay = {0, 150000000}; nanosleep(&delay, NULL);
    MRChildRevoke((MinisRootChildControl *)opaque); return NULL;
}
static MinisRootChildResult runChildAtRoot(const char *mode, unsigned timeoutMS, int revoke, const char *root) {
    MinisRootChildControl *control = calloc(1, sizeof *control);
    pthread_mutex_init(&control->lock, NULL);
    pthread_t thread;
    if (revoke) pthread_create(&thread, NULL, revokeLater, control);
    char *argv[] = {(char *)selfPath, (char *)mode, NULL};
    MinisRootChildResult result = root
        ? MRRunChildWithRoot(selfPath, argv, timeoutMS, control, root)
        : MRRunChild(selfPath, argv, timeoutMS, control);
    if (revoke) pthread_join(thread, NULL);
    pthread_mutex_destroy(&control->lock); free(control); return result;
}
static MinisRootChildResult runChild(const char *mode, unsigned timeoutMS, int revoke) {
    return runChildAtRoot(mode, timeoutMS, revoke, NULL);
}
#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); return 1; } } while (0)
int main(int argc, char **argv) {
    if (argc == 2) return childMode(argv[1]);
    char resolved[4096]; REQUIRE(realpath(argv[0], resolved)); selfPath = resolved;
    MinisRootChildResult result = runChild("output", 2000, 0);
    REQUIRE(!result.spawnError && !result.waitError && result.exitCode == 7 && result.outSize == 3 && result.errSize == 4);
    REQUIRE(!memcmp(result.out, "abc", 3) && !memcmp(result.err, "ERR!", 4));
    MRChildFree(&result); puts("PASS root output channels and exit status");
    result = runChild("large", 3000, 0);
    REQUIRE(!result.spawnError && !result.waitError && result.exitCode == 0 && result.truncated && result.outSize == MINIS_ROOT_OUTPUT_CAP);
    MRChildFree(&result); puts("PASS root output bound and no deadlock");
    result = runChildAtRoot("env", 2000, 0, "/tmp/minis-root-command-test");
    REQUIRE(!result.spawnError && !result.waitError && result.exitCode == 0);
    REQUIRE(strstr(result.out, "PATH=/tmp/minis-root-command-test/usr/bin:/tmp/minis-root-command-test/usr/sbin:") != NULL);
    REQUIRE(strstr(result.out, "TMPDIR=/tmp/minis-root-command-test/var/tmp") != NULL);
    MRChildFree(&result); puts("PASS explicit bootstrap PATH and TMPDIR");
    result = runChild("wait", 200, 0);
    REQUIRE(!result.spawnError && result.timedOut && !result.cancelled && result.signal == SIGKILL);
    MRChildFree(&result); puts("PASS root timeout and reap");
    result = runChild("wait", 2000, 1);
    REQUIRE(!result.spawnError && result.cancelled && !result.timedOut && result.signal == SIGKILL);
    MRChildFree(&result); puts("PASS root cancellation and reap");
    result = runChild("descendant", 250, 0);
    REQUIRE(!result.spawnError && result.timedOut);
    MRChildFree(&result); puts("PASS descendant-held pipe cleanup");
    return 0;
}
