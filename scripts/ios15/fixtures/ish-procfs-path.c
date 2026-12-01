// Host-only filesystem seam. The body placeholder receives the exact pinned
// fs/path.c (original or overlay); never installed into the running guest.
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#define MAX_PATH 4096
#define MAX_NAME 255
#define _EINVAL -22
#define _ENOENT -2
#define _ENAMETOOLONG -36
#define _ELOOP -40
#define _ENOTDIR -20
#define N_SYMLINK_FOLLOW 1
#define N_SYMLINK_NOFOLLOW 2
#define AC_X 1
#define LOCK_INITIALIZER PTHREAD_MUTEX_INITIALIZER
typedef pthread_mutex_t lock_t;
static void lock(lock_t *p) { assert(pthread_mutex_lock(p)==0); }
static void unlock(lock_t *p) { assert(pthread_mutex_unlock(p)==0); }
struct fd { const char *path; };
struct statbuf { int mode; };
struct fs_ops { int (*readlink)(void *, const char *, char *, size_t); int (*stat)(void *, const char *, struct statbuf *); };
struct mount { const struct fs_ops *fs; };
struct fs_info { lock_t lock; struct fd *root, *pwd; };
struct task { int pid; struct fs_info *fs; };
static __thread struct task *current;
#define AT_PWD ((struct fd *)-1)
static bool path_is_normalized(const char *p);
static int mock_stat(void *m, const char *p, struct statbuf *s) { (void)m; (void)p; s->mode=S_IFDIR|0755; return 0; }
static int disk_readlink(void *m, const char *path, char *out, size_t size) {
    (void)m;
    if (!strcmp(path,"/alias")) { assert(size>16); strcpy(out,"/proc/self/stat"); return 15; }
    return _EINVAL;
}
static int proc_readlink(void *m, const char *path, char *out, size_t size) {
    (void)m;
    if (!strcmp(path,"/self")) return snprintf(out,size,"%d/",current->pid);
    return _EINVAL;
}
static const struct fs_ops procfs={proc_readlink,mock_stat};
static const struct fs_ops diskfs={disk_readlink,mock_stat};
static struct mount proc_mount={&procfs}, disk_mount={&diskfs};
static struct mount *find_mount_and_trim_path(char *path) {
    const char *prefixes[]={"/proc", "/otherproc"};
    for (unsigned i=0;i<2;i++) {
        size_t n=strlen(prefixes[i]);
        if (!strncmp(path,prefixes[i],n) && (path[n]=='/' || path[n]=='\0')) {
            memmove(path,path+n,strlen(path+n)+1); return &proc_mount;
        }
    }
    return &disk_mount;
}
static void mount_release(struct mount *m) { (void)m; }
static int generic_getpath(struct fd *fd, char *out) { strcpy(out,fd->path); return 0; }
static int access_check(struct statbuf *s, int c) { (void)s; (void)c; return 0; }
@@PRODUCTION@@
static struct fd root={"/"}, relative={"/proc"};
static struct fs_info fs={LOCK_INITIALIZER,&root,&root};
static void check(int pid, const char *path, struct fd *at, const char *expected) {
    struct task task={pid,&fs}; current=&task; char out[MAX_PATH];
    assert(path_normalize(at,path,out,N_SYMLINK_FOLLOW)==0);
    assert(!strcmp(out,expected));
}
#ifndef EXPECT_SHARED_CACHE_BUG
static void *thread_check(void *argument) {
    int pid=(int)(uintptr_t)argument; char want[64]; snprintf(want,sizeof(want),"/proc/%d/stat",pid);
    for (int i=0;i<1000;i++) check(pid,"/proc/self/stat",&root,want);
    return NULL;
}
#endif
int main(void) {
    check(10,"/proc/self/stat",&root,"/proc/10/stat");
#ifdef EXPECT_SHARED_CACHE_BUG
    // Original globally cached /proc/self still resolves PID 10 for PID 11.
    // This is the actual ps exit-47/cross-task self-identity counterexample.
    check(11,"/proc/self/stat",&root,"/proc/10/stat");
    (void)relative;
    puts("PASS: original fs/path.c reproduces cross-PID self cache corruption");
#else
    check(11,"/proc/self/stat",&root,"/proc/11/stat");
    check(12,"/alias",&root,"/proc/12/stat");
    check(13,"/alias",&root,"/proc/13/stat");
    check(14,"self/stat",&relative,"/proc/14/stat");
    check(15,"self/stat",&relative,"/proc/15/stat");
    check(16,"/proc/../proc/self/stat",&root,"/proc/16/stat");
    check(17,"/otherproc/self/stat",&root,"/otherproc/17/stat");
    check(18,"/otherproc/self/stat",&root,"/otherproc/18/stat");
    check(19,"/usr/bin/tool",&root,"/usr/bin/tool");
    check(20,"/usr/bin/tool",&root,"/usr/bin/tool");
    uint64_t stats[6]; path_cache_stats(stats); assert(stats[0]>=1);
    pthread_t a,b;
    assert(!pthread_create(&a,NULL,thread_check,(void *)(uintptr_t)30));
    assert(!pthread_create(&b,NULL,thread_check,(void *)(uintptr_t)31));
    assert(!pthread_join(a,NULL)); assert(!pthread_join(b,NULL));
    puts("PASS: real patched fs/path.c, direct/alias/relative/dotdot/bind and 2000 concurrent self resolutions; ordinary cache retained");
#endif
}
