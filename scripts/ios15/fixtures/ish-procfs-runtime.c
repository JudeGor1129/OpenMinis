// Opt-in runtime acceptance INSIDE the newly built iSH. No real caller
// environ is read/logged: the inspected child execs with ONLY these known
// non-secret variables. No REA code, credentials or ps output is forged.
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static const char marker[]="MINIS_PROCFS_FIXTURE=isolated";
static const char token[]="REA_PROCESS_RUN_ID=minis-public-fixture-only";
static void byte_write(int fd, char c) { assert(write(fd,&c,1)==1); }
static char byte_read(int fd) { char c; assert(read(fd,&c,1)==1); return c; }
static void path_for(char *out, size_t size, pid_t pid, const char *name) {
    assert(snprintf(out,size,"/proc/%ld/%s",(long)pid,name)>0);
}
static int read_env_fd(int fd) {
    char data[262144];
    ssize_t n=read(fd,data,sizeof(data));
    if (n<0) return errno;
    assert(n>0);
    bool found_marker=false,found_token=false;
    size_t at=0;
    while(at<(size_t)n) {
        size_t len=strnlen(data+at,(size_t)n-at); assert(len<(size_t)n-at);
        if(!strcmp(data+at,marker)) found_marker=true;
        if(!strcmp(data+at,token)) found_token=true;
        // Parent-only is a public test sentinel, NOT a real secret.
        assert(strncmp(data+at,"MINIS_PROCFS_PARENT_ONLY=",25)!=0);
        at+=len+1;
    }
    assert(found_marker&&found_token);
    return 0;
}
static int read_env(pid_t pid) {
    char path[80]; path_for(path,sizeof(path),pid,"environ");
    int fd=open(path,O_RDONLY); if(fd<0) return errno;
    int result=read_env_fd(fd); assert(close(fd)==0); return result;
}
static unsigned long long birth(pid_t pid) {
    char path[80],buf[4096]; path_for(path,sizeof(path),pid,"stat");
    int fd=open(path,O_RDONLY); assert(fd>=0);
    ssize_t n=read(fd,buf,sizeof(buf)-1); assert(n>0); assert(close(fd)==0); buf[n]=0;
    char *p=strrchr(buf,')'); assert(p); p+=2;
    unsigned field=3; char *save=NULL;
    for(char *word=strtok_r(p," ", &save);word;word=strtok_r(NULL," ",&save),field++)
        if(field==22) { unsigned long long value=strtoull(word,NULL,10); assert(value>0); return value; }
    assert(!"missing real stat field 22"); return 0;
}
static void credentials(pid_t pid, uid_t uid, gid_t gid) {
    char path[80],buf[4096]; path_for(path,sizeof(path),pid,"status");
    int fd=open(path,O_RDONLY); assert(fd>=0);
    ssize_t n=read(fd,buf,sizeof(buf)-1); assert(n>0); assert(close(fd)==0); buf[n]=0;
    char *u=strstr(buf,"Uid:"),*g=strstr(buf,"Gid:"); assert(u&&g);
    unsigned a,b,c,d; assert(sscanf(u,"Uid: %u %u %u %u",&a,&b,&c,&d)==4);
    assert(a==uid&&b==uid&&c==uid&&d==uid);
    assert(sscanf(g,"Gid: %u %u %u %u",&a,&b,&c,&d)==4);
    assert(a==gid&&b==gid&&c==gid&&d==gid);
}
static void wait_ok(pid_t pid) { int status; assert(waitpid(pid,&status,0)==pid); assert(WIFEXITED(status)&&WEXITSTATUS(status)==0); }
static void observer(pid_t target, uid_t uid, gid_t gid, bool denied) {
    pid_t pid=fork(); assert(pid>=0);
    if(pid==0) {
        assert(setgid(gid)==0); assert(setuid(uid)==0);
        int result=read_env(target);
        assert(denied ? result==EACCES||result==EPERM : result==0);
        _exit(0);
    }
    wait_ok(pid);
}
int main(int argc,char **argv) {
    if(argc==4&&!strcmp(argv[1],"--isolated-child")) {
        int input=atoi(argv[2]),output=atoi(argv[3]);
        byte_write(output,'E');
        for(;;) {
            char c=byte_read(input);
            if(c=='q') _exit(0);
            if(c=='u') { assert(setgid(42423)==0); assert(setuid(42423)==0); assert(prctl(PR_SET_DUMPABLE,1,0,0,0)==0); }
            else if(c=='d') assert(prctl(PR_SET_DUMPABLE,0,0,0,0)==0);
            else assert(!"unknown command");
            byte_write(output,c);
        }
    }
    if(access("/proc/self/status",F_OK)!=0) {
        fputs("FAIL: running kernel lacks /proc/self/status; rebuild/install the patched app first\n",stderr);
        return 1;
    }
    (void)birth(getpid()); // fail before forking when the old kernel reports 0
    assert(setenv("MINIS_PROCFS_PARENT_ONLY","public-sentinel",1)==0);
    int to_child[2],from_child[2]; assert(pipe(to_child)==0&&pipe(from_child)==0);
    pid_t child=fork(); assert(child>=0);
    if(child==0) {
        close(to_child[1]);close(from_child[0]); byte_write(from_child[1],'F');
        assert(byte_read(to_child[0])=='e');
        char input[24],output[24]; snprintf(input,sizeof(input),"%d",to_child[0]); snprintf(output,sizeof(output),"%d",from_child[1]);
        char *args[]={argv[0],"--isolated-child",input,output,NULL};
        char *env[]={(char *)marker,(char *)token,NULL};
        execve(argv[0],args,env); _exit(127);
    }
    close(to_child[0]);close(from_child[1]); assert(byte_read(from_child[0])=='F');
    unsigned long long first=birth(child);
    // No environment read until the isolated exec has explicitly acknowledged.
    byte_write(to_child[1],'e'); assert(byte_read(from_child[0])=='E');
    assert(birth(child)==first); credentials(child,getuid(),getgid()); assert(read_env(child)==0);
    if(geteuid()==0) {
        observer(child,42424,42424,true); // real different guest credentials
        byte_write(to_child[1],'u'); assert(byte_read(from_child[0])=='u');
        credentials(child,42423,42423); assert(birth(child)==first);
        observer(child,42423,42423,false); // real matching non-root creds
        byte_write(to_child[1],'d'); assert(byte_read(from_child[0])=='d');
        observer(child,42423,42423,true); // matching creds, non-dumpable denied
        assert(read_env(child)==0); // iSH's root privilege is explicit
    } else puts("SKIP: privileged cross-UID/dumpability probes need guest root");
    byte_write(to_child[1],'q'); wait_ok(child);close(to_child[1]);close(from_child[0]);
    puts("PASS: real isolated child status/environ, exec-stable nonzero identity and permission boundaries; no environment bytes logged");
    return 0;
}
