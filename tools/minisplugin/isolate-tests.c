#include "MPIsolate.h"
#include <stdio.h>
#include <string.h>
int main(void) {
    if (!MPIsolateTest()) return 1;
    char out[4096];
    for(int i=0;i<100;i++) {
        int n=MPIsolateRun("return sdk.input.split('').reverse().join('');", "{\"input\":\"abc\",\"settings\":{}}",out);
        if(n!=3 || memcmp(out,"cba",3)) return 2;
    }
    puts("PASS: JS isolation, timeout, output and heap limits, fresh runtime x100");
    return 0;
}
