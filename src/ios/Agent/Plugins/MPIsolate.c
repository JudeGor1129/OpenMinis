#include "MPIsolate.h"
#include "QuickJS/quickjs.h"
#include <time.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <pthread.h>
// Zero native objects are exposed. No std/os, async jobs, files, module loader,
// network or blocking primitives. A runtime belongs to exactly one invocation.
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + t.tv_nsec / 1e9;
}
static int expired(JSRuntime *rt, void *p) {
    (void)rt; return now() >= *(const double*)p;
}
// Only return a bounded line number; never export error messages or JS stacks.
static int failure(JSContext *ctx, int code, int *line) {
    JSValue exc = JS_GetException(ctx);
    if (line && JS_IsError(ctx,exc)) {
        JSValue stack = JS_GetPropertyStr(ctx,exc,"stack");
        if (JS_IsString(stack)) {
            const char *s = JS_ToCString(ctx, stack);
            if (s) {
                const char *p = strstr(s, "plugin.js:");
                if (p) {
                    long n = strtol(p+strlen("plugin.js:"),NULL,10);
                    if (n>1 && n<8196) *line = (int)n-1;
                }
                JS_FreeCString(ctx,s);
            }
        }
        JS_FreeValue(ctx,stack);
    }
    JS_FreeValue(ctx,exc);
    return code;
}
int MPIsolateRunDetailed(const char *code, const char *payload, char *out, int *line) {
    if (line) *line=0;
    if (!code || !payload || !out || strlen(code)>8192 || strlen(payload)>65536) return -1;
    if (pthread_mutex_trylock(&gate)) return -4;
    const char *fmt = "(function(sdk){'use strict';Object.freeze(sdk.settings);if(sdk.args)Object.freeze(sdk.args);if(sdk.file)Object.freeze(sdk.file);if(sdk.host)Object.freeze(sdk.host);if(sdk.context)Object.freeze(sdk.context);if(sdk.kv)Object.freeze(sdk.kv);Object.freeze(sdk);\n%s\n})";
    size_t cap = strlen(code)+strlen(fmt)+1;
    char *src = malloc(cap);
    int rc=-1;
    JSRuntime *rt=NULL;
    JSContext *ctx=NULL;
    double limit=now()+0.10;
    if (!src) goto done;
    snprintf(src, cap, fmt, code);
    rt=JS_NewRuntime();
    if (!rt) goto done;
    JS_SetMemoryLimit(rt, 4*1024*1024);
    JS_SetMaxStackSize(rt, 128*1024);
    JS_SetInterruptHandler(rt, expired, &limit);
    ctx=JS_NewContextRaw(rt);
    if (!ctx || JS_AddIntrinsicBaseObjects(ctx) || JS_AddIntrinsicEval(ctx) || JS_AddIntrinsicJSON(ctx)) goto done;
    JSValue fn=JS_Eval(ctx,src,strlen(src),"plugin.js",JS_EVAL_TYPE_GLOBAL|JS_EVAL_FLAG_STRICT);
    if (JS_IsException(fn)) rc = failure(ctx,-5,line);
    if (JS_IsFunction(ctx,fn)) {
        JSValue sdk=JS_ParseJSON(ctx,payload,strlen(payload),"sdk");
        if (!JS_IsException(sdk)) {
            JSValue result=JS_Call(ctx,fn,JS_UNDEFINED,1,&sdk);
            if (JS_IsException(result)) rc = failure(ctx,-6,line);
            else if (!JS_IsString(result)) rc = -7;
            if (JS_IsString(result)) {
                size_t n=0;
                const char *s=JS_ToCStringLen(ctx,&n,result);
                if (s) {
                    if (n<=4096) { memcpy(out,s,n); rc=(int)n; } else rc=-3;
                    JS_FreeCString(ctx,s);
                }
            }
            JS_FreeValue(ctx,result);
        }
        JS_FreeValue(ctx,sdk);
    }
    JS_FreeValue(ctx,fn);
 done:
    if (ctx) JS_FreeContext(ctx);
    if (rt) JS_FreeRuntime(rt);
    free(src);
    if (now()>=limit) rc=-2;
    pthread_mutex_unlock(&gate);
    return rc;
}
int MPIsolateRun(const char *code, const char *payload, char *out) {
    return MPIsolateRunDetailed(code,payload,out,NULL);
}
int MPIsolateTest(void) {
    char out[4096];
    const char *json="{\"settings\":{},\"input\":\"a\"}";
    const char *probe="if(typeof fetch!=='undefined'||typeof std!=='undefined'||typeof os!=='undefined'||typeof process!=='undefined'||typeof require!=='undefined'||typeof globalThis.old!=='undefined') throw 1; globalThis.old=1;return sdk.input.toUpperCase();";
    for (int i=0;i<8;i++) if (MPIsolateRun(probe,json,out)!=1 || out[0]!='A') return 0;
    if (MPIsolateRun("while(true){}",json,out)!=-2) return 0;
    if (MPIsolateRun("return 'a'.repeat(5000);",json,out)!=-3) return 0;
    if (MPIsolateRun("return 'x'.repeat(8000000);",json,out)>=0) return 0;
    return MPIsolateRun(probe,json,out)==1;
}
