#include "MPIsolate.h"
#include <stdio.h>
#include <string.h>
int main(void) {
    if (!MPIsolateTest()) return 1;
    char out[4096]; int line=0;
    const char *sdk="{\"settings\":{},\"args\":{\"a\":2,\"b\":3}}";
    if (MPIsolateRunDetailed("let a=2;\nreturn missing(a);",sdk,out,&line)!=-6 || line!=2) {
        printf("unexpected stack line: %d\n",line);return 3;
    }
    if (MPIsolateRunDetailed("return (;",sdk,out,&line)!=-5) return 4;
    if (MPIsolateRun("return 1;",sdk,out)!=-7) return 5;
    if (MPIsolateRun("return JSON.stringify({total:sdk.args.a+sdk.args.b});",sdk,out)!=11 || memcmp(out,"{\"total\":5}",11)) return 6;
    if (MPIsolateRun("sdk.args.a=42;return 'unexpected';",sdk,out)>=0) return 7;
    for(int i=0;i<100;i++) {
        int n=MPIsolateRun("return sdk.input.split('').reverse().join('');", "{\"input\":\"abc\",\"settings\":{}}",out);
        if(n!=3 || memcmp(out,"cba",3)) return 2;
    }
    puts("PASS: JS isolation, timeout, output and heap limits, fresh runtime x100");
    return 0;
}
