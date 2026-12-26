#ifndef MINIS_ROOT_OPERATIONS_H
#define MINIS_ROOT_OPERATIONS_H
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <limits.h>
#include "BootstrapPath.h"
#include "RootCommandProcess.h"

#define MINIS_ROOT_FILE_LIMIT (32u * 1024u * 1024u)
static inline int MROPackageID(const char *p) {
    if (!p || strlen(p) < 2 || strlen(p) > 128 || *p == '-') return 0;
    for (; *p; ++p) if (!( (*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') || strchr("+.-", *p) )) return 0;
    return 1;
}
static inline int MROManagedLabel(const char *p, int expert) {
    if (!MROPackageID(p)) return 0;
    return expert || ((strncmp(p, "com.judegor.", 12) == 0 && strlen(p) > 12) ||
                      (strncmp(p, "com.openminis.", 14) == 0 && strlen(p) > 14));
}

static pthread_mutex_t MROActiveLock = PTHREAD_MUTEX_INITIALIZER;
static MinisRootChildControl *MROActiveChild = NULL;
static inline void MROSetActiveChild(MinisRootChildControl *control) {
    pthread_mutex_lock(&MROActiveLock); MROActiveChild = control; pthread_mutex_unlock(&MROActiveLock);
}
static inline void MROClearActiveChild(MinisRootChildControl *control) {
    pthread_mutex_lock(&MROActiveLock); if (MROActiveChild == control) MROActiveChild = NULL; pthread_mutex_unlock(&MROActiveLock);
}
static inline void MRORevokeActiveChild(void) {
    pthread_mutex_lock(&MROActiveLock); MinisRootChildControl *control = MROActiveChild;
    if (control) MRChildRevoke(control); pthread_mutex_unlock(&MROActiveLock);
}

static void MROEmit(NSDictionary *object, int code) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    if (!data) _exit(74);
    const uint8_t *p = data.bytes; size_t left = data.length;
    while (left) { ssize_t n = write(STDOUT_FILENO, p, left); if (n < 0 && errno == EINTR) continue; if (n <= 0) _exit(74); p += n; left -= (size_t)n; }
    (void)write(STDOUT_FILENO, "\n", 1); _exit(code);
}
static void MROFail(NSString *action, NSString *code, NSString *message) {
    MROEmit(@{@"protocol": @3, @"ok": @NO, @"action": action ?: @"unknown", @"code": code ?: @"error", @"stage": @"root-operation", @"error": message ?: @"Operation failed"}, 1);
}
static NSString *MROHexSHA(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    static const char h[] = "0123456789abcdef"; char out[65];
    for (int i = 0; i < 32; i++) { out[i * 2] = h[digest[i] >> 4]; out[i * 2 + 1] = h[digest[i] & 15]; }
    out[64] = 0; return [NSString stringWithUTF8String:out];
}
static NSString *MRORequired(NSDictionary *request, NSString *key, NSString *action) {
    id value = request[key];
    if (![value isKindOfClass:NSString.class] || ![(NSString *)value length]) MROFail(action, @"invalid_request", [NSString stringWithFormat:@"Missing %@", key]);
    return value;
}
static NSDictionary *MROIDs(void) {
    return @{@"uid": @(getuid()), @"euid": @(geteuid()), @"gid": @(getgid()), @"egid": @(getegid()), @"root_verified": @(getuid() == 0 && geteuid() == 0 && getgid() == 0 && getegid() == 0)};
}
static NSString *MROStateBase(NSString *action) {
    NSString *base = MinisStateDirectoryForBootstrap(BootstrapRoot);
    if (!base.length) MROFail(action, @"bootstrap_missing", @"Selected bootstrap cannot resolve.");
    struct stat st;
    if (lstat(base.fileSystemRepresentation, &st) != 0) {
        if (errno != ENOENT || mkdir(base.fileSystemRepresentation, 0700) != 0)
            MROFail(action, @"state_create_failed", @"Cannot create root operation state.");
        if (getuid() == 0 && chown(base.fileSystemRepresentation, 501, 501) != 0)
            MROFail(action, @"state_owner_failed", @"Cannot assign state directory to the app user.");
    }
    if (lstat(base.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode) ||
        (st.st_mode & 077) || (st.st_uid != 0 && st.st_uid != 501))
        MROFail(action, @"state_invalid", @"Root operation state directory is unsafe.");
    for (NSString *name in @[@"Backups", @"Audit", @"Files"]) {
        NSString *child = [base stringByAppendingPathComponent:name];
        BOOL created = mkdir(child.fileSystemRepresentation, 0700) == 0;
        if (!created && errno != EEXIST) MROFail(action, @"state_create_failed", @"Cannot create state subdirectory.");
        if (created && st.st_uid == 501 && getuid() == 0) (void)chown(child.fileSystemRepresentation, 501, st.st_gid);
        struct stat childStat;
        if (lstat(child.fileSystemRepresentation, &childStat) || !S_ISDIR(childStat.st_mode) || S_ISLNK(childStat.st_mode) ||
            childStat.st_uid != st.st_uid || (childStat.st_mode & 077))
            MROFail(action, @"state_invalid", @"State subdirectory is unsafe.");
    }
    if (![MinisCanonicalPath(base) isEqualToString:base])
        MROFail(action, @"state_invalid", @"Root operation state path is not canonical.");
    return base;
}
static void MROFsyncDir(NSString *path, NSString *action) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0 || fsync(fd)) { if (fd >= 0) close(fd); MROFail(action, @"directory_sync_failed", @"Parent directory fsync failed."); }
    close(fd);
}
static void MROAtomic(NSData *data, NSString *path, mode_t mode, NSString *action) {
    NSString *dir = path.stringByDeletingLastPathComponent;
    struct stat st; if (lstat(dir.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode) || (st.st_mode & 077) != 0) MROFail(action, @"staging_parent_invalid", @"Destination parent is unsafe.");
    NSString *tmp = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@".minis-root-%@.tmp", NSUUID.UUID.UUIDString]];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode & 0777);
    if (fd < 0) MROFail(action, @"staging_open_failed", @"Cannot create staging file.");
    const uint8_t *p = data.bytes; size_t left = data.length;
    while (left) { ssize_t n = write(fd, p, left); if (n < 0 && errno == EINTR) continue; if (n <= 0) { close(fd); unlink(tmp.fileSystemRepresentation); MROFail(action, @"staging_write_failed", @"Cannot write staging file."); } p += n; left -= (size_t)n; }
    if (fsync(fd) || close(fd) || rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation)) { unlink(tmp.fileSystemRepresentation); MROFail(action, @"staging_commit_failed", @"Cannot atomically publish staging file."); }
    (void)chmod(path.fileSystemRepresentation, mode & 0777); MROFsyncDir(dir, action);
}
static BOOL MROUUID(NSString *value) { return value.length == 36 && [[NSUUID alloc] initWithUUIDString:value] != nil; }
static BOOL MROSHA(NSString *value) {
    if (value.length != 64) return NO;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    return [value rangeOfCharacterFromSet:bad].location == NSNotFound;
}
static void MROAudit(NSString *base, NSDictionary *metadata, NSString *action) {
    NSString *dir = [base stringByAppendingPathComponent:@"Audit"];
    NSString *path = [dir stringByAppendingPathComponent:@"system-access.jsonl"];
    NSMutableDictionary *entry = [metadata mutableCopy];
    entry[@"bootstrap_mode"] = BootstrapMode ?: @"rootless";
    NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:0 error:NULL];
    NSMutableData *line = [json mutableCopy]; [line appendBytes:"\n" length:1];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) MROFail(action, @"audit_open_failed", @"Cannot open audit log.");
    struct stat baseStat, auditStat;
    if (lstat(base.fileSystemRepresentation, &baseStat) || fstat(fd, &auditStat) || !S_ISREG(auditStat.st_mode) || auditStat.st_nlink != 1 ||
        (auditStat.st_uid != 0 && auditStat.st_uid != baseStat.st_uid)) {
        close(fd); MROFail(action, @"audit_invalid", @"Audit file ownership or type is unsafe.");
    }
    if (getuid() == 0 && (auditStat.st_uid != baseStat.st_uid || auditStat.st_gid != baseStat.st_gid) &&
        fchown(fd, baseStat.st_uid, baseStat.st_gid) != 0) {
        close(fd); MROFail(action, @"audit_owner_failed", @"Cannot align audit ownership with selected bootstrap state.");
    }
    (void)fchmod(fd, 0600);
    const uint8_t *p = line.bytes; size_t left = line.length;
    while (left) { ssize_t n = write(fd, p, left); if (n < 0 && errno == EINTR) continue; if (n <= 0) { close(fd); MROFail(action, @"audit_write_failed", @"Cannot write audit log."); } p += n; left -= (size_t)n; }
    if (fsync(fd) || close(fd)) MROFail(action, @"audit_sync_failed", @"Cannot sync audit log.");
    MROFsyncDir(dir, action);
}
static NSData *MROChunk(NSDictionary *request, NSString *action) {
    NSString *encoded = MRORequired(request, @"chunk_base64", action);
    if (encoded.length > 2400000) MROFail(action, @"chunk_too_large", @"Encoded chunk exceeds the bounded request size.");
    NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    if (!data || data.length == 0 || data.length > 1700000) MROFail(action, @"chunk_invalid", @"Chunk is not bounded base64 data.");
    return data;
}
static NSString *MROFilePath(NSString *base, NSString *stageID, NSString *suffix, NSString *action) {
    NSString *dir = [base stringByAppendingPathComponent:@"Files"];
    struct stat st;
    if (lstat(dir.fileSystemRepresentation, &st) != 0) {
        if (mkdir(dir.fileSystemRepresentation, 0700) && errno != EEXIST) MROFail(action, @"file_staging_create_failed", @"Cannot create file staging directory.");
        (void)chmod(dir.fileSystemRepresentation, 0700);
    }
    if (lstat(dir.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) || S_ISLNK(st.st_mode) || (st.st_mode & 077) != 0) MROFail(action, @"file_staging_invalid", @"File staging directory is unsafe.");
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", stageID, suffix]];
}
static NSString *MROCopyTargetPhysicalPath(NSString *target, NSString *action) {
    NSString *logicalRoot = [BootstrapMode isEqualToString:@"rootless"]
        ? @"/var/jb/Library/MobileSubstrate/DynamicLibraries"
        : @"/Library/MobileSubstrate/DynamicLibraries";
    if (![target isKindOfClass:NSString.class] || !target.isAbsolutePath || target.length > PATH_MAX - 1 ||
        ![target hasPrefix:[logicalRoot stringByAppendingString:@"/"]] || [target containsString:@"//"] ||
        ![target.stringByStandardizingPath isEqualToString:target] ||
        [target rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        MROFail(action, @"copy_target_invalid", @"Target must be one canonical DynamicLibraries file.");
    for (NSString *part in target.pathComponents)
        if ([part isEqualToString:@"."] || [part isEqualToString:@".."]) MROFail(action, @"copy_target_invalid", @"Dot path components are forbidden.");
    NSString *name = target.lastPathComponent;
    if (!name.length || name.length > 128 ||
        (![name.pathExtension.lowercaseString isEqualToString:@"dylib"] && ![name.pathExtension.lowercaseString isEqualToString:@"plist"]))
        MROFail(action, @"copy_extension_denied", @"Only a dylib or companion plist can be copied into DynamicLibraries.");
    NSString *physical = MinisSystemAccessPhysicalPath(target, BootstrapMode, BootstrapRoot);
    NSString *physicalRoot = MinisSystemAccessPhysicalPath(logicalRoot, BootstrapMode, BootstrapRoot);
    NSString *parent = MinisCanonicalPath(physical.stringByDeletingLastPathComponent);
    NSString *expected = MinisCanonicalPath(physicalRoot);
    if (!physical || !parent || !expected || ![parent isEqualToString:expected])
        MROFail(action, @"copy_parent_invalid", @"DynamicLibraries parent is not canonical.");
    struct stat st;
    if (lstat(physical.fileSystemRepresentation, &st) == 0)
        MROFail(action, @"copy_target_exists", @"Refusing to overwrite an existing injection file.");
    if (errno != ENOENT) MROFail(action, @"copy_target_stat_failed", @"Cannot inspect the injection target.");
    return physical;
}
static mode_t MROCopyTargetMode(NSString *target, NSString *action) {
    (void)MROCopyTargetPhysicalPath(target, action);
    return [target.pathExtension.lowercaseString isEqualToString:@"dylib"] ? 0755 : 0644;
}
static void MROFileAbort(NSDictionary *request) {
    NSString *action=@"file_abort", *mode=MRORequired(request,@"mode",action), *stageID=MRORequired(request,@"stage_id",action), *session=MRORequired(request,@"session_id",action);
    if (![mode isEqualToString:@"limited"] && ![mode isEqualToString:@"expert"]) MROFail(action,@"mode_invalid",@"File cleanup requires limited or expert mode.");
    if (!MROUUID(stageID)||!MinisSessionSystemAccessKey(session)) MROFail(action,@"request_invalid",@"File stage identity is invalid.");
    NSString *base=MROStateBase(action); for (NSString *suffix in @[@"part",@"bin",@"json"]) { NSString *path=MROFilePath(base,stageID,suffix,action); struct stat st; if(lstat(path.fileSystemRepresentation,&st)==0) { if(!S_ISREG(st.st_mode)||S_ISLNK(st.st_mode)||(st.st_mode&077)!=0) MROFail(action,@"file_stage_invalid",@"Staged file is unsafe."); if(unlink(path.fileSystemRepresentation)) MROFail(action,@"file_abort_failed",@"Cannot remove staged file."); } } MROFsyncDir([base stringByAppendingPathComponent:@"Files"],action); NSMutableDictionary *result=[MROIDs() mutableCopy]; [result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@YES,@"action":action,@"stage":@"aborted",@"session_id":session,@"stage_id":stageID}]; MROAudit(base,result,action); MROEmit(result,0);
}
static void MROFileStageChunk(NSDictionary *request) {
    NSString *action=@"file_stage_chunk", *mode=MRORequired(request,@"mode",action), *stageID=MRORequired(request,@"stage_id",action), *session=MRORequired(request,@"session_id",action), *target=MRORequired(request,@"target",action), *totalSHA=MRORequired(request,@"total_sha256",action);
    if (![mode isEqualToString:@"limited"] && ![mode isEqualToString:@"expert"]) MROFail(action,@"mode_invalid",@"File staging requires limited or expert mode.");
    if (!MROUUID(stageID)||!MinisSessionSystemAccessKey(session)||!MROSHA(totalSHA.lowercaseString)) MROFail(action,@"request_invalid",@"File stage identity is invalid.");
    mode_t fileMode=MROCopyTargetMode(target,action); (void)fileMode;
    NSNumber *offsetNumber=request[@"offset"], *totalNumber=request[@"total_bytes"]; if(![offsetNumber isKindOfClass:NSNumber.class]||![totalNumber isKindOfClass:NSNumber.class])MROFail(action,@"request_invalid",@"File chunk offset and total are required.");
    NSUInteger offset=offsetNumber.unsignedIntegerValue,total=totalNumber.unsignedIntegerValue; NSData *chunk=MROChunk(request,action); if(!total||total>MINIS_ROOT_FILE_LIMIT||offset>total||chunk.length>total-offset)MROFail(action,@"request_invalid",@"File chunk range is outside the limit.");
    NSString *base=MROStateBase(action), *part=MROFilePath(base,stageID,@"part",action), *metaPath=MROFilePath(base,stageID,@"json",action); struct stat st;
    if(offset==0){if(lstat(part.fileSystemRepresentation,&st)==0||lstat(metaPath.fileSystemRepresentation,&st)==0)MROFail(action,@"file_stage_exists",@"Stage ID already exists; refusing overwrite."); NSDictionary *meta=@{@"session_id":session,@"stage_id":stageID,@"target":target,@"total_bytes":@(total),@"sha256":totalSHA.lowercaseString}; NSData *json=[NSJSONSerialization dataWithJSONObject:meta options:0 error:NULL]; MROAtomic(json,metaPath,0600,action); int create=open(part.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0600);if(create<0)MROFail(action,@"file_stage_create_failed",@"Cannot create staged file.");close(create);}
    else { NSData *metaData=[NSData dataWithContentsOfFile:metaPath options:0 error:NULL]; NSDictionary *meta=metaData?[NSJSONSerialization JSONObjectWithData:metaData options:0 error:NULL]:nil; if(![meta isKindOfClass:NSDictionary.class]||![meta[@"session_id"] isEqual:session]||![meta[@"target"] isEqual:target]||![meta[@"total_bytes"] isEqual:totalNumber]||![meta[@"sha256"] isEqual:totalSHA.lowercaseString])MROFail(action,@"file_stage_identity_mismatch",@"File stage metadata does not match.");}
    int fd=open(part.fileSystemRepresentation,O_RDWR|O_NOFOLLOW|O_CLOEXEC);if(fd<0)MROFail(action,@"file_stage_open_failed",@"Cannot open staged file.");if(fstat(fd,&st)||!S_ISREG(st.st_mode)||(size_t)st.st_size!=offset){close(fd);MROFail(action,@"file_stage_offset_mismatch",@"File stage is not append-only.");}if(lseek(fd,(off_t)offset,SEEK_SET)<0){close(fd);MROFail(action,@"file_stage_seek_failed",@"Cannot seek staged file.");}const uint8_t *p=chunk.bytes;size_t left=chunk.length;while(left){ssize_t n=write(fd,p,left);if(n<0&&errno==EINTR)continue;if(n<=0){close(fd);MROFail(action,@"file_stage_write_failed",@"Cannot append staged file.");}p+=n;left-=n;}if(fsync(fd)||close(fd))MROFail(action,@"file_stage_sync_failed",@"Cannot sync staged file.");NSUInteger received=offset+chunk.length;BOOL final=[request[@"final"] boolValue];if(final){if(received!=total)MROFail(action,@"file_stage_incomplete",@"Final chunk does not complete file.");NSData *all=[NSData dataWithContentsOfFile:part options:NSDataReadingMappedIfSafe error:NULL];if(!all||all.length!=total||![MROHexSHA(all) isEqualToString:totalSHA.lowercaseString])MROFail(action,@"file_stage_hash_failed",@"Staged file hash failed.");NSString *bin=MROFilePath(base,stageID,@"bin",action);if(rename(part.fileSystemRepresentation,bin.fileSystemRepresentation))MROFail(action,@"file_stage_finalize_failed",@"Cannot finalize staged file.");MROFsyncDir(bin.stringByDeletingLastPathComponent,action);NSMutableDictionary *result=[MROIDs() mutableCopy];[result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@YES,@"action":action,@"stage":@"staged",@"session_id":session,@"stage_id":stageID,@"target":target,@"bytes":@(total),@"sha256":totalSHA.lowercaseString}];MROAudit(base,result,action);MROEmit(result,0);}NSMutableDictionary *result=[MROIDs() mutableCopy];[result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@YES,@"action":action,@"stage":@"chunk",@"session_id":session,@"stage_id":stageID,@"target":target,@"bytes_received":@(received),@"total_bytes":@(total)}];MROEmit(result,0);
}
static void MROFilePublish(NSDictionary *request) {
    NSString *action=@"file_publish",*mode=MRORequired(request,@"mode",action),*stageID=MRORequired(request,@"stage_id",action),*session=MRORequired(request,@"session_id",action),*target=MRORequired(request,@"target",action),*expectedSHA=MRORequired(request,@"total_sha256",action);if(![mode isEqualToString:@"limited"]&&! [mode isEqualToString:@"expert"])MROFail(action,@"mode_invalid",@"File publish requires limited or expert mode.");if(!MROUUID(stageID)||!MinisSessionSystemAccessKey(session)||!MROSHA(expectedSHA.lowercaseString))MROFail(action,@"request_invalid",@"File publish identity is invalid.");mode_t fileMode=MROCopyTargetMode(target,action);NSString *physicalTarget=MROCopyTargetPhysicalPath(target,action);NSString *base=MROStateBase(action),*bin=MROFilePath(base,stageID,@"bin",action),*metaPath=MROFilePath(base,stageID,@"json",action);NSData *metaData=[NSData dataWithContentsOfFile:metaPath options:0 error:NULL];NSDictionary *meta=metaData?[NSJSONSerialization JSONObjectWithData:metaData options:0 error:NULL]:nil; if(![meta isKindOfClass:NSDictionary.class]||![meta[@"session_id"] isEqual:session]||![meta[@"target"] isEqual:target]||![meta[@"sha256"] isEqual:expectedSHA.lowercaseString])MROFail(action,@"file_stage_identity_mismatch",@"File stage metadata does not match.");struct stat st;if(lstat(bin.fileSystemRepresentation,&st)||!S_ISREG(st.st_mode)||S_ISLNK(st.st_mode)||(st.st_mode&077)!=0)MROFail(action,@"file_stage_missing",@"Final staged file is missing or unsafe.");NSData *data=[NSData dataWithContentsOfFile:bin options:NSDataReadingMappedIfSafe error:NULL];if(!data||![MROHexSHA(data) isEqualToString:expectedSHA.lowercaseString])MROFail(action,@"file_stage_changed",@"Staged file changed after transfer.");if(link(bin.fileSystemRepresentation,physicalTarget.fileSystemRepresentation))MROFail(action,errno==EEXIST?@"copy_target_exists":@"copy_publish_failed",@"Cannot publish file without overwriting.");if(chmod(physicalTarget.fileSystemRepresentation,fileMode)||fsync(open(physicalTarget.stringByDeletingLastPathComponent.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_CLOEXEC)))MROFail(action,@"copy_sync_failed",@"Published file could not be synced.");unlink(bin.fileSystemRepresentation);unlink(metaPath.fileSystemRepresentation);MROFsyncDir([base stringByAppendingPathComponent:@"Files"],action);NSMutableDictionary *result=[MROIDs() mutableCopy];[result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@YES,@"action":action,@"stage":@"published",@"session_id":session,@"stage_id":stageID,@"target":target,@"bytes":@(data.length),@"sha256":expectedSHA.lowercaseString}];MROAudit(base,result,action);MROEmit(result,0);
}
static void MRORootCommand(NSDictionary *request) {
    NSString *action=@"root_command",*mode=MRORequired(request,@"mode",action),*operation=MRORequired(request,@"operation",action),*package=request[@"package"];
    if (![mode isEqualToString:@"limited"] && ![mode isEqualToString:@"expert"]) MROFail(action,@"mode_invalid",@"Root operations require limited or expert mode.");
    BOOL expert=[mode isEqualToString:@"expert"], status=[operation isEqualToString:@"dpkg_status"];
    if (status) {
        if (![package isKindOfClass:NSString.class] || !MROManagedLabel(package.UTF8String,expert)) MROFail(action,@"operation_denied",@"Package ID is not allowed.");
    } else if (!expert || ![operation isEqualToString:@"springboard_reload"]) {
        MROFail(action,@"operation_denied",@"Only fixed dpkg status and expert SpringBoard reload are allowed.");
    }
    NSString *program=[BootstrapRoot stringByAppendingString:status ? @"/usr/bin/dpkg" : @"/usr/bin/sbreload"];
    NSString *resolved=MinisCanonicalPath(program); struct stat st;
    if (!resolved || !MinisPathUnder(resolved,BootstrapRoot) || stat(resolved.fileSystemRepresentation,&st) ||
        !S_ISREG(st.st_mode) || (st.st_mode & 0022) || !(st.st_mode & S_IXUSR)) MROFail(action,@"bootstrap_unavailable",@"Selected fixed command is missing or unsafe.");
    char *argv[]={(char *)program.fileSystemRepresentation,status?(char *)"--status":NULL,status?(char *)package.UTF8String:NULL,NULL};
    MinisRootChildControl c; c.lock=(pthread_mutex_t)PTHREAD_MUTEX_INITIALIZER; c.pid=0; c.revoked=0; MROSetActiveChild(&c);
    MinisRootChildResult r=MRRunChildWithRoot(program.UTF8String,argv,30000,&c,BootstrapRoot.UTF8String); MROClearActiveChild(&c); pthread_mutex_destroy(&c.lock);
    NSString *out=r.out?([NSString stringWithUTF8String:r.out]?:@""): @""; NSString *err=r.err?([NSString stringWithUTF8String:r.err]?:@""): @"";
    BOOL ok=r.exitCode==0 && r.signal==0 && !r.timedOut; NSMutableDictionary *result=[MROIDs() mutableCopy];
    [result addEntriesFromDictionary:@{@"protocol":@3,@"ok":@(ok),@"action":action,@"stage":@"fixed_argv",@"operation":operation,@"exit_code":@(r.exitCode),@"signal":@(r.signal),@"timed_out":@(r.timedOut),@"output_truncated":@(r.truncated),@"stdout":out,@"stderr":err}];
    MRChildFree(&r); MROEmit(result,ok?0:1);
}

#endif
