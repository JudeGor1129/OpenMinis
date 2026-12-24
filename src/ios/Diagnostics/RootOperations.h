#ifndef MINIS_ROOT_OPERATIONS_H
#define MINIS_ROOT_OPERATIONS_H
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include "RootCommandProcess.h"
#include "JailbreakEnvironment.h"

#define MINIS_ROOT_AUDIT_LIMIT (4u * 1024u * 1024u)

static pthread_mutex_t MROActiveLock = PTHREAD_MUTEX_INITIALIZER;
static MinisRootChildControl *MROActiveChild = NULL;
static inline void MROSetActiveChild(MinisRootChildControl *c) { pthread_mutex_lock(&MROActiveLock); MROActiveChild=c; pthread_mutex_unlock(&MROActiveLock); }
static inline void MROClearActiveChild(MinisRootChildControl *c) { pthread_mutex_lock(&MROActiveLock); if(MROActiveChild==c) MROActiveChild=NULL; pthread_mutex_unlock(&MROActiveLock); }
static inline void MRORevokeActiveChild(void) { pthread_mutex_lock(&MROActiveLock); if(MROActiveChild) MRChildRevoke(MROActiveChild); pthread_mutex_unlock(&MROActiveLock); }
static void MROEmit(NSDictionary *o,int code) {
 NSData *d=[NSJSONSerialization dataWithJSONObject:o options:0 error:NULL]; if(!d)_exit(74);
 const uint8_t *p=d.bytes; size_t left=d.length; while(left){ssize_t n=write(STDOUT_FILENO,p,left);if(n<0&&errno==EINTR)continue;if(n<=0)_exit(74);p+=n;left-=(size_t)n;}(void)write(STDOUT_FILENO,"\n",1);_exit(code);
}
static NSDictionary *MROIDs(void);
static void MROFail(NSString *a,NSString *c,NSString *m){NSMutableDictionary *r=[MROIDs() mutableCopy];[r addEntriesFromDictionary:@{@"protocol":@3,@"ok":@NO,@"action":a?:@"unknown",@"code":c?:@"error",@"stage":@"root-operation",@"error":m?:@"Operation failed"}];MROEmit(r,1);}
static NSDictionary *MROIDs(void){NSString *root=JBRoot();return @{@"uid":@(getuid()),@"euid":@(geteuid()),@"gid":@(getgid()),@"egid":@(getegid()),@"root_verified":@(getuid()==0&&geteuid()==0&&getgid()==0&&getegid()==0),@"jailbreak_environment":JBEnvironment(),@"bootstrap_root":root?:@"unresolved"};}
static NSString *MRORequired(NSDictionary *r,NSString *k,NSString *a){id v=r[k];if(![v isKindOfClass:NSString.class]||![v length])MROFail(a,@"invalid_request",[NSString stringWithFormat:@"Missing %@",k]);return v;}
static BOOL MROPackageID(const char *p){if(!p||strlen(p)<2||strlen(p)>128||*p=='-')return NO;for(;*p;p++)if(!((*p>='a'&&*p<='z')||(*p>='0'&&*p<='9')||strchr("+.-",*p)))return NO;return YES;}
static BOOL MROManaged(const char *p,BOOL expert){return MROPackageID(p)&&(expert||(!strncmp(p,"com.judegor.",12)||!strncmp(p,"com.openminis.",14)));}
static NSString *MROAuditDirectory(NSString *action,BOOL create){
 NSString *base=create?JBState():JBStateExisting();if(!base)MROFail(action,@"state_directory_invalid",@"Protected system-access state is unavailable.");
 NSString *path=[base stringByAppendingPathComponent:@"Audit"];struct stat st;
 if(lstat(path.fileSystemRepresentation,&st)!=0){if(errno!=ENOENT||!create)MROFail(action,@"audit_missing",@"Audit directory is unavailable.");if(mkdir(path.fileSystemRepresentation,0700)!=0&&errno!=EEXIST)MROFail(action,@"audit_create_failed",@"Cannot create audit directory.");}
 int fd=open(path.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW);if(fd<0)MROFail(action,@"audit_invalid",@"Audit directory is not a real directory.");
 if(fstat(fd,&st)||!S_ISDIR(st.st_mode)||S_ISLNK(st.st_mode)||(st.st_mode&0777)!=0700||(st.st_uid!=0&&st.st_uid!=501)){close(fd);MROFail(action,@"audit_invalid",@"Audit directory owner or permissions are unsafe.");}
 if(st.st_uid==501&&(fchown(fd,0,0)!=0||fchmod(fd,0700)!=0)){close(fd);MROFail(action,@"audit_owner_failed",@"Cannot promote audit directory ownership.");}
 if(fstat(fd,&st)||st.st_uid!=0||st.st_gid!=0||(st.st_mode&0777)!=0700){close(fd);MROFail(action,@"audit_invalid",@"Audit directory owner or permissions are unsafe.");}if(fsync(fd)!=0){close(fd);MROFail(action,@"audit_sync_failed",@"Cannot sync audit directory.");}close(fd);return path;
}
static void MROAppendAudit(NSString *session,NSString *operation,id package,int exitCode,NSString *action){
 NSString *dir=MROAuditDirectory(action,YES);NSString *path=[dir stringByAppendingPathComponent:@"system-access.jsonl"];
 NSMutableDictionary *record=[@{@"session_id":session,@"audit_id":NSUUID.UUID.UUIDString,@"action":action,@"operation":operation,@"exit_code":@(exitCode),@"at":@([[NSDate date] timeIntervalSince1970]),@"uid":@(getuid()),@"euid":@(geteuid())} mutableCopy];if([package isKindOfClass:NSString.class])record[@"package"]=package;
 NSData *json=[NSJSONSerialization dataWithJSONObject:record options:0 error:NULL];if(!json)MROFail(action,@"audit_encode_failed",@"Cannot encode root-operation audit record.");NSMutableData *line=[json mutableCopy];[line appendBytes:"\n" length:1];int fd=open(path.fileSystemRepresentation,O_WRONLY|O_APPEND|O_CREAT|O_CLOEXEC|O_NOFOLLOW,0600);if(fd<0)MROFail(action,@"audit_open_failed",@"Cannot open audit log.");if(flock(fd,LOCK_EX)!=0){close(fd);MROFail(action,@"audit_lock_failed",@"Cannot lock audit log.");}struct stat st;if(fstat(fd,&st)||!S_ISREG(st.st_mode)||st.st_nlink!=1||S_ISLNK(st.st_mode)||st.st_size<0||(st.st_uid!=0&&st.st_uid!=501)){close(fd);MROFail(action,@"audit_file_invalid",@"Audit file owner or permissions are unsafe.");}if(st.st_uid==501&&(fchown(fd,0,0)!=0||fchmod(fd,0600)!=0)){close(fd);MROFail(action,@"audit_owner_failed",@"Cannot promote audit file ownership.");}if((uint64_t)st.st_size>MINIS_ROOT_AUDIT_LIMIT||line.length>MINIS_ROOT_AUDIT_LIMIT-(NSUInteger)st.st_size||fchmod(fd,0600)!=0||fstat(fd,&st)||st.st_uid!=0||st.st_gid!=0||(st.st_mode&0777)!=0600){close(fd);MROFail(action,@"audit_file_invalid",@"Audit file owner, permissions, or size are unsafe.");}const uint8_t *p=line.bytes;size_t left=line.length;while(left){ssize_t n=write(fd,p,left);if(n<0&&errno==EINTR)continue;if(n<=0){close(fd);MROFail(action,@"audit_write_failed",@"Cannot append audit record.");}p+=n;left-=(size_t)n;}if(fsync(fd)!=0){close(fd);MROFail(action,@"audit_sync_failed",@"Cannot sync audit record.");}if(close(fd)!=0)MROFail(action,@"audit_close_failed",@"Cannot close audit record.");MROAuditDirectory(action,NO);
}
static void MRORootCommand(NSDictionary *request) {
 NSString *a=@"root_command",*mode=MRORequired(request,@"mode",a),*op=MRORequired(request,@"operation",a),*session=MRORequired(request,@"session_id",a);id rawPackage=request[@"package"];NSString *pkg=[rawPackage isKindOfClass:NSString.class]?rawPackage:nil;
 if(!MinisSessionSystemAccessKey(session))MROFail(a,@"session_id_invalid",@"A persisted session is required.");if(![mode isEqualToString:@"limited"]&&![mode isEqualToString:@"expert"])MROFail(a,@"mode_invalid",@"Root operation requires limited or expert mode.");
 BOOL expert=[mode isEqualToString:@"expert"];NSString *programPath=nil;char *argv[4]={0};if([op isEqualToString:@"dpkg_status"]&&pkg&&MROManaged(pkg.UTF8String,expert)){programPath=JBPhysical(@"/var/jb/usr/bin/dpkg");if(!programPath)MROFail(a,@"bootstrap_missing",@"The active jailbreak bootstrap could not be resolved.");argv[0]=(char*)programPath.fileSystemRepresentation;argv[1]=(char*)"--status";argv[2]=(char*)pkg.UTF8String;}else if([op isEqualToString:@"springboard_reload"]&&expert){programPath=JBPhysical(@"/var/jb/usr/bin/sbreload");if(!programPath)MROFail(a,@"bootstrap_missing",@"The active jailbreak bootstrap could not be resolved.");argv[0]=(char*)programPath.fileSystemRepresentation;}else MROFail(a,@"operation_denied",@"Only fixed dpkg_status and expert springboard_reload operations are allowed; no shell.");
 NSString *root=JBRoot();if(!root)MROFail(a,@"bootstrap_missing",@"The active jailbreak bootstrap could not be resolved.");MinisRootChildControl c;c.lock=(pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER;c.pid=0;c.revoked=0;MROSetActiveChild(&c);MinisRootChildResult r=MRRunChildWithRoot(programPath.fileSystemRepresentation,argv,30000,&c,root.fileSystemRepresentation);MROClearActiveChild(&c);NSString *out=r.out?([NSString stringWithUTF8String:r.out]?:@""): @"",*err=r.err?([NSString stringWithUTF8String:r.err]?:@""): @"";BOOL ok=r.exitCode==0&&r.signal==0&&!r.timedOut&&!r.cancelled;MROAppendAudit(session,op,pkg,r.exitCode,a);NSMutableDictionary *result=[MROIDs() mutableCopy];[result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@(ok),@"action":a,@"stage":@"fixed_argv",@"operation":op,@"exit_code":@(r.exitCode),@"signal":@(r.signal),@"timed_out":@(r.timedOut),@"cancelled":@(r.cancelled),@"output_truncated":@(r.truncated),@"stdout":out,@"stderr":err}];MRChildFree(&r);MROEmit(result,ok?0:1);
}
#endif
