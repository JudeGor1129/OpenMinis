#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <limits.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <dlfcn.h>
#include <unistd.h>
#include "HelperLease.h"
#import "../../src/ios/Diagnostics/SessionSystemAccessPolicy.h"
#import "../../src/ios/Diagnostics/RootOperations.h"
#import "../../src/ios/Diagnostics/JailbreakEnvironment.h"

#define READ_LIMIT (256u * 1024u)
#define CONTENT_LIMIT (1024u * 1024u)
#define BACKUP_LIMIT (2u * 1024u * 1024u)
#define PROTOCOL_VERSION 2

static NSString *ExecutionStage = @"startup";
static NSDictionary *IdentityFields(void) {
    return @{@"uid": @(getuid()), @"euid": @(geteuid()),
             @"gid": @(getgid()), @"egid": @(getegid()),
             @"root_verified": @(getuid() == 0 && geteuid() == 0 && getgid() == 0 && getegid() == 0),
             @"jailbreak_environment": JBEnvironment(),
             @"bootstrap_root": JBRoot() ?: @"unresolved"};
}

static void Emit(NSDictionary *object, int code) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
    if (!data) _exit(74);
    const uint8_t *bytes = data.bytes;
    size_t remaining = data.length;
    while (remaining) {
        ssize_t count = write(STDOUT_FILENO, bytes, remaining);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) _exit(74);
        bytes += count;
        remaining -= (size_t)count;
    }
    (void)write(STDOUT_FILENO, "\n", 1);
    _exit(code);
}

static void Fail(NSString *action, NSString *code, NSString *message) {
    NSMutableDictionary *result = [IdentityFields() mutableCopy];
    NSNumber *protocol = [@[@"root_command", @"system_access_audit"] containsObject:action] ? @3 : @PROTOCOL_VERSION;
    [result addEntriesFromDictionary:@{@"protocol": protocol, @"ok": @NO,
           @"action": action ?: @"unknown", @"code": code ?: @"error",
           @"stage": ExecutionStage ?: @"unknown",
           @"error": message ?: @"Request failed."}];
    Emit(result, 1);
}

static NSString *StateBase(NSString *action) {
    NSString *base = JBState();
    if (!base) Fail(action, @"state_directory_invalid", @"Active RootHide/rootless bootstrap or protected helper state is unavailable.");
    return base;
}

static NSString *HexSHA(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    static const char hex[] = "0123456789abcdef";
    char out[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        out[i * 2] = hex[digest[i] >> 4]; out[i * 2 + 1] = hex[digest[i] & 15];
    }
    out[sizeof(out) - 1] = 0;
    return [NSString stringWithUTF8String:out];
}

static BOOL IsSHA(NSString *value) {
    if (value.length != 64) return NO;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    return [value rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static BOOL Under(NSString *path, NSString *prefix) {
    return [path isEqualToString:prefix] || [path hasPrefix:[prefix stringByAppendingString:@"/"]];
}

static NSArray<NSString *> *PermanentDenies(void) {
    NSString *root = JBRoot() ?: @"/var/jb";
    NSString *secondary = JBSecondary(root);
    NSMutableArray *denied = [@[@"/var/Keychains", @"/private/var/Keychains",
             @"/var/mobile/Library/Keychains", @"/private/var/mobile/Library/Keychains",
             @"/var/db", @"/private/var/db", @"/dev", @"/private/dev",
             @"/var/jb/basebin", @"/var/jb/var/lib/dyld", @"/var/jb/System/Library/Caches/com.apple.dyld"] mutableCopy];
    [denied addObjectsFromArray:@[[root stringByAppendingPathComponent:@"basebin"], [root stringByAppendingPathComponent:@"var/lib/dyld"], [root stringByAppendingPathComponent:@"System/Library/Caches/com.apple.dyld"]]];
    if (secondary) [denied addObject:[secondary stringByAppendingPathComponent:@"var/lib/dyld"]];
    return denied;
}

static NSDictionary<NSString *, NSString *> *AllowedRoots(NSString *mode, BOOL writing) {
    if (!writing) {
        return @{
            @"/var/log": @"diagnostic-read",
            @"/var/mobile/Library/Logs": @"diagnostic-read",
            @"/var/jb/var/log": @"jailbreak-read",
            @"/var/jb/var/lib/dpkg": @"package-metadata-read",
            @"/var/jb/Library/PreferenceLoader": @"preferences-read",
            @"/var/jb/Library/PreferenceBundles": @"preferences-read",
            @"/var/jb/Library/MobileSubstrate/DynamicLibraries": @"injection-read",
            @"/var/jb/etc/apt": @"package-config-read"
        };
    }
    NSMutableDictionary *roots = [@{
        @"/var/jb/var/tmp": @"limited",
        @"/var/jb/Library/PreferenceLoader": @"limited",
        @"/var/jb/Library/PreferenceBundles": @"limited",
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries": @"limited",
        @"/var/jb/var/mobile/Library/Preferences": @"limited"
    } mutableCopy];
    if ([mode isEqualToString:@"expert"]) {
        roots[@"/var/jb/etc"] = @"expert";
        roots[@"/var/jb/usr/local"] = @"expert";
        roots[@"/var/jb/Library/LaunchDaemons"] = @"expert";
    }
    return roots;
}

@interface SafePath : NSObject
@property(nonatomic, copy) NSString *literal;
@property(nonatomic, copy) NSString *real;
@property(nonatomic, copy) NSString *tier;
@end

@implementation SafePath
@end

static SafePath *ValidateTarget(NSString *raw, BOOL mayNotExist, NSString *action, NSString *mode, BOOL writing) {
    if (![raw isKindOfClass:NSString.class] || !raw.isAbsolutePath || raw.length > PATH_MAX - 1 ||
        [raw containsString:@"//"] || [raw rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        Fail(action, @"path_invalid", @"Path must be a canonical absolute path.");
    for (NSString *part in raw.pathComponents)
        if ([part isEqualToString:@"."] || [part isEqualToString:@".."]) Fail(action, @"path_invalid", @"Dot path components are forbidden.");
    if (![raw.stringByStandardizingPath isEqualToString:raw])
        Fail(action, @"path_invalid", @"Path must already be standardized.");
    raw = JBLogical(raw);
    if (!raw) Fail(action, @"path_invalid", @"Path could not be mapped into a validated active bootstrap.");
    for (NSString *deny in PermanentDenies()) if (Under(raw, deny))
        Fail(action, @"path_permanently_denied", @"Credential, launchd, trust/basebin paths are permanently denied.");
    if (Under(raw, @"/System") || Under(raw, @"/private/preboot") || Under(raw, @"/Applications") ||
        Under(raw, @"/bin") || Under(raw, @"/sbin") || Under(raw, @"/usr/bin") || Under(raw, @"/usr/sbin"))
        Fail(action, @"raw_os_path_denied", @"Raw OS, application, executable, and preboot paths are never writable.");
    NSDictionary<NSString *, NSString *> *roots = AllowedRoots(mode, writing);
    NSString *matchedRoot = nil, *tier = nil;
    for (NSString *root in roots) if (Under(raw, root) && (!matchedRoot || root.length > matchedRoot.length)) {
        matchedRoot = root; tier = roots[root];
    }
    if (!matchedRoot) Fail(action, @"path_outside_tiers", @"Path is outside the reviewed read/write tiers.");
    if (writing) {
        NSString *ext = raw.pathExtension.lowercaseString;
        NSSet *textExtensions = [NSSet setWithArray:@[@"plist", @"strings", @"json", @"txt", @"conf", @"cfg", @"list", @"sources", @"sh"]];
        if ([matchedRoot containsString:@"MobileSubstrate/DynamicLibraries"] && ![ext isEqualToString:@"plist"])
            Fail(action, @"extension_denied", @"DynamicLibraries writes are limited to companion plist files; dylib replacement is not supported.");
        if ([matchedRoot containsString:@"LaunchDaemons"] && ![ext isEqualToString:@"plist"])
            Fail(action, @"extension_denied", @"LaunchDaemons writes are limited to plist files.");
        if (ext.length && ![textExtensions containsObject:ext])
            Fail(action, @"extension_denied", @"Only reviewed text/config file extensions are writable.");
    }
    NSString *physicalRoot = JBRoot();
    if (!physicalRoot) Fail(action, @"bootstrap_missing", @"Active jailbreak bootstrap could not be resolved.");
    NSString *ioPath = JBPhysical(raw);
    if (!ioPath) Fail(action, @"path_invalid", @"Jailbreak path could not be mapped safely.");
    struct stat lst;
    BOOL exists = lstat(ioPath.fileSystemRepresentation, &lst) == 0;
    if (exists && S_ISLNK(lst.st_mode)) Fail(action, @"symlink_denied", @"Target symlinks are forbidden.");
    if (exists && !S_ISREG(lst.st_mode)) Fail(action, @"not_regular", @"Target must be a regular file.");
    if (!exists && (!mayNotExist || errno != ENOENT)) Fail(action, @"target_missing", @"Target does not exist.");
    NSString *probe = exists ? ioPath : ioPath.stringByDeletingLastPathComponent;
    char resolved[PATH_MAX];
    if (!realpath(probe.fileSystemRepresentation, resolved)) Fail(action, @"realpath_failed", @"Target parent cannot be resolved.");
    NSString *real = [NSString stringWithUTF8String:resolved];
    if (!exists) real = [real stringByAppendingPathComponent:ioPath.lastPathComponent];
    NSString *logicalRoot = JBPhysical(matchedRoot);
    if (!logicalRoot) Fail(action, @"tier_unavailable", @"The selected path tier is not installed.");
    NSString *realRoot = JBReal(logicalRoot);
    if (!realRoot || !Under(real, realRoot)) Fail(action, @"realpath_outside_tier", @"Resolved path escapes its reviewed tier.");
    BOOL logicalJailbreak = [matchedRoot hasPrefix:@"/var/jb/"];
    if (logicalJailbreak && !JBInsideRoot(real, physicalRoot)) Fail(action, @"realpath_outside_bootstrap", @"Resolved path escapes the active jailbreak bootstrap.");
    for (NSString *deny in PermanentDenies()) if (Under(real, deny))
        Fail(action, @"path_permanently_denied", @"Resolved path enters a permanent deny tier.");
    SafePath *safe = [SafePath new];
    safe.literal = JBLogical(raw) ?: raw;
    safe.real = real;
    safe.tier = tier;
    return safe;
}

static NSData *ReadRegular(NSString *path, NSUInteger limit, struct stat *snapshot, NSString *action) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) Fail(action, @"open_failed", [NSString stringWithFormat:@"Cannot open target: %s", strerror(errno)]);
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_size < 0 || (uint64_t)st.st_size > limit) {
        close(fd); Fail(action, @"size_or_type_denied", [NSString stringWithFormat:@"Regular file exceeds %lu-byte bound.", (unsigned long)limit]);
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    uint8_t *p = data.mutableBytes; size_t left = data.length;
    while (left) {
        ssize_t n = read(fd, p, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { close(fd); Fail(action, @"read_failed", @"Target changed or could not be read completely."); }
        p += n; left -= (size_t)n;
    }
    close(fd); if (snapshot) *snapshot = st; return data;
}

static NSData *ReadStateFile(NSString *base, NSString *directory, NSString *name, NSUInteger limit, NSString *action) {
    struct stat rootStat;
    int rootFD = open(base.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (rootFD < 0 || fstat(rootFD, &rootStat) || !S_ISDIR(rootStat.st_mode) ||
        (rootStat.st_mode & 0777) != 0700 || (rootStat.st_uid != 0 && rootStat.st_uid != 501)) {
        if (rootFD >= 0) close(rootFD);
        Fail(action, @"state_directory_invalid", @"Protected helper state is unsafe.");
    }
    int directoryFD = openat(rootFD, directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    close(rootFD);
    struct stat directoryStat;
    if (directoryFD < 0 || fstat(directoryFD, &directoryStat) || !S_ISDIR(directoryStat.st_mode) ||
        directoryStat.st_uid != rootStat.st_uid || directoryStat.st_gid != rootStat.st_gid || (directoryStat.st_mode & 0777) != 0700) {
        if (directoryFD >= 0) close(directoryFD);
        Fail(action, @"state_directory_invalid", @"Protected helper state subdirectory is unsafe.");
    }
    int fd = openat(directoryFD, name.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    close(directoryFD);
    if (fd < 0) return nil;
    struct stat fileStat;
    if (fstat(fd, &fileStat) || !S_ISREG(fileStat.st_mode) || fileStat.st_nlink != 1 || fileStat.st_size < 0 ||
        (uint64_t)fileStat.st_size > limit || fileStat.st_uid != rootStat.st_uid ||
        fileStat.st_gid != rootStat.st_gid || (fileStat.st_mode & 0777) != 0600) {
        close(fd);
        Fail(action, @"state_file_invalid", @"Protected helper state file is unsafe or exceeds its size limit.");
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)fileStat.st_size];
    uint8_t *cursor = data.mutableBytes; size_t remaining = data.length;
    while (remaining) {
        ssize_t count = read(fd, cursor, remaining);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { close(fd); Fail(action, @"state_file_read_failed", @"Protected state file changed or could not be read completely."); }
        cursor += count; remaining -= (size_t)count;
    }
    close(fd);
    return data;
}

static void PromoteStateFiles(int directoryFD, uid_t uid, gid_t gid, NSString *directory, NSString *action) {
    int scanFD = dup(directoryFD);
    DIR *items = scanFD >= 0 ? fdopendir(scanFD) : NULL;
    if (!items) { if (scanFD >= 0) close(scanFD); Fail(action, @"state_scan_failed", @"Cannot inspect protected state files."); }
    NSUInteger limit = [directory isEqualToString:@"Audit"] ? (4u * 1024u * 1024u) : BACKUP_LIMIT;
    struct dirent *entry = NULL;
    while ((entry = readdir(items))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        struct stat before;
        if (fstatat(directoryFD, entry->d_name, &before, AT_SYMLINK_NOFOLLOW) || !S_ISREG(before.st_mode) || before.st_nlink != 1 || before.st_size < 0 || (uint64_t)before.st_size > limit) {
            closedir(items); Fail(action, @"state_file_invalid", @"State contains a non-regular or oversized file.");
        }
        int fileFD = openat(directoryFD, entry->d_name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        struct stat after;
        if (fileFD < 0 || fstat(fileFD, &after) || !S_ISREG(after.st_mode) || after.st_nlink != 1 || before.st_dev != after.st_dev || before.st_ino != after.st_ino) {
            if (fileFD >= 0) close(fileFD); closedir(items); Fail(action, @"state_file_race", @"State file changed during validation.");
        }
        if (after.st_uid != uid || after.st_gid != gid) {
            if (uid != 0 || after.st_uid != 501 || fchown(fileFD, uid, gid) != 0) {
                close(fileFD); closedir(items); Fail(action, @"state_file_owner_failed", @"Cannot safely promote legacy state file ownership.");
            }
        }
        if (fchmod(fileFD, 0600) != 0) { close(fileFD); closedir(items); Fail(action, @"state_file_mode_failed", @"Cannot secure state file permissions."); }
        close(fileFD);
    }
    closedir(items);
    (void)directory;
}

static void MakeStateDirectories(NSString *base, NSString *action) {
    struct stat baseStat;
    if (lstat(base.fileSystemRepresentation, &baseStat) || !S_ISDIR(baseStat.st_mode) ||
        S_ISLNK(baseStat.st_mode) || (baseStat.st_mode & 077) ||
        (baseStat.st_uid != 0 && baseStat.st_uid != 501))
        Fail(action, @"state_directory_invalid", @"System-access state root is unsafe.");
    for (NSString *name in @[@"Backups", @"Audit"]) {
        NSString *path = [base stringByAppendingPathComponent:name];
        BOOL created = mkdir(path.fileSystemRepresentation, 0700) == 0;
        if (!created && errno != EEXIST) Fail(action, @"state_directory_failed", @"Cannot create helper state directory.");
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        struct stat st;
        if (fd < 0 || fstat(fd, &st) || !S_ISDIR(st.st_mode)) {
            if (fd >= 0) close(fd);
            Fail(action, @"state_directory_invalid", @"Helper state directory is not a real directory.");
        }
        if (created || (baseStat.st_uid == 0 && st.st_uid == 501)) {
            if (fchown(fd, baseStat.st_uid, baseStat.st_gid) != 0) { close(fd); Fail(action, @"state_directory_owner_failed", @"Cannot set helper state directory owner."); }
            PromoteStateFiles(fd, baseStat.st_uid, baseStat.st_gid, name, action);
        } else if (st.st_uid != baseStat.st_uid || st.st_gid != baseStat.st_gid) {
            close(fd); Fail(action, @"state_directory_invalid", @"Existing helper state directory owner is unsafe.");
        }
        if (fchmod(fd, 0700) != 0 || fstat(fd, &st) || st.st_uid != baseStat.st_uid ||
            st.st_gid != baseStat.st_gid || (st.st_mode & 077)) {
            close(fd); Fail(action, @"state_directory_invalid", @"Helper state directory permissions are unsafe.");
        }
        close(fd);
    }
}

static void WriteAllOrFail(int fd, NSData *data, NSString *action) {
    const uint8_t *p = data.bytes; size_t left = data.length;
    while (left) {
        ssize_t n = write(fd, p, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) Fail(action, @"write_failed", [NSString stringWithFormat:@"Write failed: %s", strerror(errno)]);
        p += n; left -= (size_t)n;
    }
}

static void SyncDirectory(NSString *directory, NSString *action) {
    int fd = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0 || fsync(fd) != 0) { if (fd >= 0) close(fd); Fail(action, @"directory_sync_failed", @"Parent directory fsync failed."); }
    close(fd);
}

static void AtomicData(NSData *data, NSString *path, mode_t mode, NSString *action) {
    NSString *directory = path.stringByDeletingLastPathComponent;
    NSString *temp = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@".minis-%@.tmp", NSUUID.UUID.UUIDString]];
    int fd = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode & 0777);
    if (fd < 0) Fail(action, @"temp_create_failed", @"Cannot create atomic temporary file.");
    WriteAllOrFail(fd, data, action);
    if (fsync(fd) != 0) { close(fd); unlink(temp.fileSystemRepresentation); Fail(action, @"file_sync_failed", @"Temporary file fsync failed."); }
    if (close(fd) != 0) { unlink(temp.fileSystemRepresentation); Fail(action, @"file_close_failed", @"Temporary file close failed."); }
    if (rename(temp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
        unlink(temp.fileSystemRepresentation); Fail(action, @"rename_failed", [NSString stringWithFormat:@"Atomic rename failed: %s", strerror(errno)]);
    }
    SyncDirectory(directory, action);
}

static BOOL SameSnapshot(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
           a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec;
}

static void AppendAudit(NSString *base, NSDictionary *metadata, NSString *action) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:NULL];
    if (!json) Fail(action, @"audit_encode_failed", @"Cannot encode durable audit record.");
    NSMutableData *line = [json mutableCopy]; [line appendBytes:"\n" length:1];
    NSString *path = [[base stringByAppendingPathComponent:@"Audit"] stringByAppendingPathComponent:@"system-access.jsonl"];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) Fail(action, @"audit_open_failed", @"Cannot open durable audit log.");
    if (flock(fd, LOCK_EX) != 0) { close(fd); Fail(action, @"audit_lock_failed", @"Cannot lock durable audit log."); }
    struct stat baseStat, auditStat;
    if (lstat(base.fileSystemRepresentation, &baseStat) || !S_ISDIR(baseStat.st_mode) ||
        (baseStat.st_mode & 0777) != 0700 || (baseStat.st_uid != 0 && baseStat.st_uid != 501) ||
        fstat(fd, &auditStat) || !S_ISREG(auditStat.st_mode) || auditStat.st_nlink != 1 || auditStat.st_size < 0 ||
        auditStat.st_uid != baseStat.st_uid || auditStat.st_gid != baseStat.st_gid) {
        close(fd); Fail(action, @"audit_file_invalid", @"Audit state owner or type is unsafe.");
    }
    if ((uint64_t)auditStat.st_size > 4u * 1024u * 1024u ||
        line.length > 4u * 1024u * 1024u - (NSUInteger)auditStat.st_size) {
        close(fd); Fail(action, @"audit_size_limit", @"Durable audit log exceeds its bounded size.");
    }
    if (fchmod(fd, 0600) != 0 || fstat(fd, &auditStat) ||
        (auditStat.st_mode & 0777) != 0600 || auditStat.st_uid != baseStat.st_uid ||
        auditStat.st_gid != baseStat.st_gid) {
        close(fd); Fail(action, @"audit_file_invalid", @"Audit file permissions are unsafe.");
    }
    WriteAllOrFail(fd, line, action);
    if (fsync(fd) != 0) { close(fd); Fail(action, @"audit_sync_failed", @"Durable audit sync failed."); }
    if (close(fd) != 0) Fail(action, @"audit_sync_failed", @"Durable audit close failed.");
    SyncDirectory([base stringByAppendingPathComponent:@"Audit"], action);
}

static NSDictionary *CommonResult(NSString *action) {
    NSMutableDictionary *result = [IdentityFields() mutableCopy];
    [result addEntriesFromDictionary:@{@"protocol": @PROTOCOL_VERSION, @"ok": @YES,
        @"action": action, @"stage": ExecutionStage ?: @"unknown"}];
    return result;
}

static NSDictionary *MutableCommon(NSString *action) { return [CommonResult(action) mutableCopy]; }

static NSString *RequiredString(NSDictionary *request, NSString *key, NSString *action) {
    id value = request[key];
    if (![value isKindOfClass:NSString.class] || ![(NSString *)value length])
        Fail(action, @"invalid_request", [NSString stringWithFormat:@"Missing string field %@.", key]);
    return value;
}

static NSString *RequiredMode(NSDictionary *request, NSString *action, BOOL writing) {
    NSString *mode = RequiredString(request, @"mode", action);
    if (![@[@"readonly", @"limited", @"expert"] containsObject:mode])
        Fail(action, @"mode_invalid", @"mode must be readonly, limited, or expert.");
    if (writing && [mode isEqualToString:@"readonly"])
        Fail(action, @"write_mode_required", @"Write and rollback require limited or expert mode.");
    return mode;
}

static void DoIdentity(NSString *action) {
    NSMutableDictionary *result = [MutableCommon(action) mutableCopy];
    result[@"helper_version"] = @"2.3";
    result[@"capabilities"] = @[@"bounded_utf8_read", @"atomic_utf8_write", @"rollback", @"fixed_root_commands", @"structured_command_output"];
    BOOL root = [result[@"root_verified"] boolValue];
    result[@"ok"] = @(root);
    if (!root) {
        result[@"code"] = @"root_not_verified";
        result[@"error"] = @"Helper launched but did not receive real uid/euid/gid/egid 0.";
    }
    Emit(result, root ? 0 : 77);
}

static void DoRead(NSDictionary *request, NSString *action) {
    NSString *sessionID = RequiredString(request, @"session_id", action);
    if (!MinisSessionSystemAccessKey(sessionID)) Fail(action, @"session_id_invalid", @"A persisted session is required.");
    NSString *mode = RequiredMode(request, action, NO);
    SafePath *safe = ValidateTarget(RequiredString(request, @"path", action), NO, action, mode, NO);
    NSUInteger asked = [request[@"max_bytes"] isKindOfClass:NSNumber.class] ? [request[@"max_bytes"] unsignedIntegerValue] : 131072;
    if (asked == 0 || asked > READ_LIMIT) Fail(action, @"read_bound_invalid", @"max_bytes must be 1...262144.");
    NSData *data = ReadRegular(safe.real, asked, NULL, action);
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) Fail(action, @"not_utf8", @"Target is not valid UTF-8.");
    NSMutableDictionary *result = [MutableCommon(action) mutableCopy];
    [result addEntriesFromDictionary:@{@"path": safe.literal, @"real_path": safe.real, @"tier": safe.tier,
        @"bytes": @(data.length), @"sha256": HexSHA(data), @"content": text}];
    Emit(result, 0);
}

static void StoreBackup(NSString *base, NSString *auditID, NSData *oldData, NSDictionary *meta, NSString *action) {
    MakeStateDirectories(base, action);
    NSString *dir = [base stringByAppendingPathComponent:@"Backups"];
    NSString *dataPath = [dir stringByAppendingPathComponent:[auditID stringByAppendingString:@".data"]];
    NSString *jsonPath = [dir stringByAppendingPathComponent:[auditID stringByAppendingString:@".json"]];
    NSString *lockPath = [dir stringByAppendingPathComponent:@".backup.lock"];
    int lockFD = open(lockPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lockFD < 0 || flock(lockFD, LOCK_EX) != 0) { if (lockFD >= 0) close(lockFD); Fail(action, @"backup_lock_failed", @"Cannot lock backup state."); }
    struct stat existing;
    if (lstat(dataPath.fileSystemRepresentation, &existing) == 0 || lstat(jsonPath.fileSystemRepresentation, &existing) == 0) {
        flock(lockFD, LOCK_UN); close(lockFD); Fail(action, @"audit_id_reused", @"The audit ID already has backup state; refusing overwrite.");
    }
    if (oldData) AtomicData(oldData, dataPath, 0600, action);
    NSData *json = [NSJSONSerialization dataWithJSONObject:meta options:0 error:NULL];
    AtomicData(json, jsonPath, 0600, action);
    flock(lockFD, LOCK_UN); close(lockFD);
}

static NSDictionary *LoadBackup(NSString *base, NSString *auditID, NSString *action) {
    if (![[NSUUID alloc] initWithUUIDString:auditID]) Fail(action, @"invalid_audit_id", @"audit_id must be a UUID.");
    NSData *data = ReadStateFile(base, @"Backups", [auditID stringByAppendingString:@".json"], 65536, action);
    if (!data) Fail(action, @"backup_missing", @"Rollback metadata is missing.");
    NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![meta isKindOfClass:NSDictionary.class] || ![meta[@"audit_id"] isEqual:auditID])
        Fail(action, @"backup_invalid", @"Rollback metadata is invalid.");
    return meta;
}

static void DoWrite(NSDictionary *request, NSString *base, NSString *action) {
    NSString *mode = RequiredMode(request, action, YES);
    NSString *sessionID = RequiredString(request, @"session_id", action);
    if (!MinisSessionSystemAccessKey(sessionID)) Fail(action, @"session_id_invalid", @"A persisted session is required.");
    NSString *path = RequiredString(request, @"path", action);
    NSString *content = RequiredString(request, @"content", action);
    NSString *expected = RequiredString(request, @"expected_sha256", action).lowercaseString;
    NSString *auditID = RequiredString(request, @"audit_id", action);
    if (![[NSUUID alloc] initWithUUIDString:auditID]) Fail(action, @"invalid_audit_id", @"audit_id must be a UUID.");
    if (![expected isEqualToString:@"missing"] && !IsSHA(expected)) Fail(action, @"expected_sha_invalid", @"expected_sha256 must be lowercase SHA-256 or missing.");
    NSData *newData = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (!newData || newData.length > CONTENT_LIMIT) Fail(action, @"content_too_large", @"UTF-8 content exceeds 1 MiB.");
    SafePath *safe = ValidateTarget(path, YES, action, mode, YES);
    struct stat originalStat = {0};
    BOOL existed = lstat(safe.real.fileSystemRepresentation, &originalStat) == 0;
    NSString *ioPath = safe.real;
    NSData *oldData = nil;
    NSString *beforeSHA = nil;
    if (existed) {
        oldData = ReadRegular(ioPath, BACKUP_LIMIT, &originalStat, action); beforeSHA = HexSHA(oldData);
        if (![expected isEqualToString:beforeSHA]) Fail(action, @"expected_sha_mismatch", @"Target changed since it was read; no write occurred.");
    } else if (![expected isEqualToString:@"missing"]) {
        Fail(action, @"expected_sha_mismatch", @"Target is missing but expected_sha256 did not say missing.");
    }
    NSString *afterSHA = HexSHA(newData);
    NSDictionary *backup = @{@"session_id": sessionID, @"state_version": @1, @"audit_id": auditID, @"path": safe.literal,
        @"real_path": safe.real, @"tier": safe.tier, @"original_exists": @(existed),
        @"before_sha256": beforeSHA ?: (id)NSNull.null, @"after_sha256": afterSHA,
        @"before_mode": @(existed ? (originalStat.st_mode & 0777) : 0),
        @"created_at": @([[NSDate date] timeIntervalSince1970])};
    StoreBackup(base, auditID, oldData, backup, action);
    // Re-check immediately before rename. Both content and inode/timestamp snapshot
    // must still match the caller's expected state.
    if (existed) {
        struct stat currentStat; NSData *current = ReadRegular(ioPath, BACKUP_LIMIT, &currentStat, action);
        if (!SameSnapshot(originalStat, currentStat) || ![HexSHA(current) isEqualToString:expected])
            Fail(action, @"expected_sha_race", @"Target raced after backup; no write occurred.");
    } else {
        struct stat check; if (lstat(ioPath.fileSystemRepresentation, &check) == 0 || errno != ENOENT)
            Fail(action, @"expected_sha_race", @"Target appeared before atomic rename; no write occurred.");
    }
    AtomicData(newData, ioPath, existed ? (originalStat.st_mode & 0777) : 0644, action);
    NSMutableDictionary *metadata = [NSMutableDictionary dictionaryWithDictionary:@{
        @"session_id": sessionID, @"audit_id": auditID, @"action": action, @"path": safe.literal, @"real_path": safe.real,
        @"tier": safe.tier, @"before_sha256": beforeSHA ?: (id)NSNull.null, @"after_sha256": afterSHA,
        @"bytes_before": @(oldData.length), @"bytes_after": @(newData.length),
        @"backup_available": @YES, @"at": @([[NSDate date] timeIntervalSince1970]),
        @"uid": @(getuid()), @"euid": @(geteuid())}];
    AppendAudit(base, metadata, action);
    NSMutableDictionary *result = [MutableCommon(action) mutableCopy]; [result addEntriesFromDictionary:metadata];
    Emit(result, 0);
}

static void DoRollback(NSDictionary *request, NSString *base, NSString *action) {
    NSString *mode = RequiredMode(request, action, YES);
    NSString *sessionID = RequiredString(request, @"session_id", action);
    if (!MinisSessionSystemAccessKey(sessionID)) Fail(action, @"session_id_invalid", @"A persisted session is required.");
    NSString *sourceID = RequiredString(request, @"rollback_audit_id", action);
    NSString *newAuditID = RequiredString(request, @"audit_id", action);
    if (![[NSUUID alloc] initWithUUIDString:newAuditID]) Fail(action, @"invalid_audit_id", @"audit_id must be a UUID.");
    MakeStateDirectories(base, action);
    NSDictionary *backup = LoadBackup(base, sourceID, action);
    // Refuse foreign and pre-session-policy backups BEFORE reading/restoring
    // any target. Possessing an audit UUID is not authorization to roll it back.
    if (!MinisSessionAuditOwnerMatches(backup, sessionID))
        Fail(action, @"rollback_session_mismatch", @"This backup belongs to another session or has no session binding.");
    NSString *path = RequiredString(backup, @"path", action);
    NSString *afterSHA = RequiredString(backup, @"after_sha256", action);
    SafePath *safe = ValidateTarget(path, NO, action, mode, YES);
    NSString *ioPath = safe.real;
    struct stat currentStat; NSData *current = ReadRegular(ioPath, BACKUP_LIMIT, &currentStat, action);
    if (![HexSHA(current) isEqualToString:afterSHA])
        Fail(action, @"rollback_race", @"Current file no longer matches the audited write; rollback refused.");
    BOOL originalExists = [backup[@"original_exists"] boolValue];
    NSString *restoredSHA = nil; NSUInteger restoredBytes = 0;
    if (originalExists) {
        NSString *dataName = [sourceID stringByAppendingString:@".data"];
        NSData *old = ReadStateFile(base, @"Backups", dataName, BACKUP_LIMIT, action);
        NSString *expectedBefore = [backup[@"before_sha256"] isKindOfClass:NSString.class] ? backup[@"before_sha256"] : nil;
        if (!old || old.length > BACKUP_LIMIT || !expectedBefore || ![HexSHA(old) isEqualToString:expectedBefore])
            Fail(action, @"backup_corrupt", @"Rollback backup content failed integrity validation.");
        // One last snapshot check closes the normal read/confirm/write race.
        struct stat latest; NSData *latestData = ReadRegular(ioPath, BACKUP_LIMIT, &latest, action);
        if (!SameSnapshot(currentStat, latest) || ![HexSHA(latestData) isEqualToString:afterSHA])
            Fail(action, @"rollback_race", @"Current file changed before rollback rename.");
        mode_t mode = [backup[@"before_mode"] unsignedShortValue] & 0777;
        AtomicData(old, ioPath, mode ?: 0644, action); restoredSHA = HexSHA(old); restoredBytes = old.length;
    } else {
        struct stat latest; NSData *latestData = ReadRegular(ioPath, BACKUP_LIMIT, &latest, action);
        if (!SameSnapshot(currentStat, latest) || ![HexSHA(latestData) isEqualToString:afterSHA])
            Fail(action, @"rollback_race", @"Current file changed before creation rollback.");
        if (unlink(ioPath.fileSystemRepresentation) != 0) Fail(action, @"rollback_unlink_failed", @"Cannot remove the file created by the audited write.");
        SyncDirectory(ioPath.stringByDeletingLastPathComponent, action);
    }
    NSDictionary *metadata = @{@"session_id": sessionID, @"audit_id": newAuditID, @"action": action, @"rollback_of": sourceID,
        @"path": safe.literal, @"real_path": safe.real, @"tier": safe.tier,
        @"before_sha256": afterSHA, @"after_sha256": restoredSHA ?: (id)NSNull.null,
        @"bytes_before": @(current.length), @"bytes_after": @(restoredBytes), @"backup_available": @NO,
        @"at": @([[NSDate date] timeIntervalSince1970]), @"uid": @(getuid()), @"euid": @(geteuid())};
    MakeStateDirectories(base, action); AppendAudit(base, metadata, action);
    NSMutableDictionary *result = [MutableCommon(action) mutableCopy]; [result addEntriesFromDictionary:metadata];
    Emit(result, 0);
}


static NSString *MROAuditString(id value, NSUInteger limit) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = value;
    return text.length > limit ? [text substringToIndex:limit] : text;
}
static void DoSystemAccessAudit(NSDictionary *request) {
    NSString *action = @"system_access_audit";
    NSString *session = MRORequired(request, @"session_id", action);
    if (!MinisSessionSystemAccessKey(session)) MROFail(action, @"session_id_invalid", @"A persisted session is required.");
    (void)RequiredMode(request, action, NO);
    NSUInteger limit = [request[@"limit"] isKindOfClass:NSNumber.class] ? [request[@"limit"] unsignedIntegerValue] : 100;
    if (!limit || limit > 100) MROFail(action, @"limit_invalid", @"Audit limit must be in 1...100.");
    NSString *base = JBStateExisting();
    if (!base) {
        NSMutableDictionary *empty = [IdentityFields() mutableCopy];
        [empty addEntriesFromDictionary:@{@"protocol": @3, @"ok": @YES, @"action": action, @"stage": @"bounded_session_audit", @"entries": @[]}];
        Emit(empty, 0);
    }
    NSString *directory = [base stringByAppendingPathComponent:@"Audit"];
    struct stat directoryStat;
    if (lstat(directory.fileSystemRepresentation, &directoryStat) != 0 && errno == ENOENT) {
        NSMutableDictionary *empty = [IdentityFields() mutableCopy];
        [empty addEntriesFromDictionary:@{@"protocol": @3, @"ok": @YES, @"action": action, @"stage": @"bounded_session_audit", @"entries": @[]}];
        Emit(empty, 0);
    }
    int dirfd = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (dirfd < 0 || fstat(dirfd, &directoryStat) || !S_ISDIR(directoryStat.st_mode) ||
        (directoryStat.st_mode & 0777) != 0700 || (directoryStat.st_uid != 0 && directoryStat.st_uid != 501) ||
        directoryStat.st_gid != (directoryStat.st_uid == 0 ? 0 : 501)) {
        if (dirfd >= 0) close(dirfd);
        MROFail(action, @"audit_invalid", @"Audit directory is unsafe.");
    }
    NSString *path = [directory stringByAppendingPathComponent:@"system-access.jsonl"];
    int fd = openat(dirfd, "system-access.jsonl", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    close(dirfd);
    NSMutableArray *entries = [NSMutableArray array];
    if (fd < 0 && errno != ENOENT) MROFail(action, @"audit_open_failed", @"Cannot safely read audit metadata.");
    if (fd >= 0) {
        if (flock(fd, LOCK_SH) != 0) { close(fd); MROFail(action, @"audit_lock_failed", @"Cannot lock audit metadata for reading."); }
        struct stat st;
        if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_size < 0 || st.st_size > 4 * 1024 * 1024 ||
            st.st_uid != directoryStat.st_uid || st.st_gid != directoryStat.st_gid || (st.st_mode & 0777) != 0600)
            { close(fd); MROFail(action, @"audit_invalid", @"Audit metadata file owner, permissions, type, or size are unsafe."); }
        off_t start = st.st_size > 1024 * 1024 ? st.st_size - 1024 * 1024 : 0;
        if (lseek(fd, start, SEEK_SET) < 0) { close(fd); MROFail(action, @"audit_read_failed", @"Cannot seek audit metadata."); }
        NSMutableData *data = [NSMutableData dataWithCapacity:(NSUInteger)(st.st_size - start)];
        uint8_t chunk[16384]; ssize_t n;
        while ((n = read(fd, chunk, sizeof(chunk))) > 0) [data appendBytes:chunk length:(NSUInteger)n];
        close(fd);
        if (n < 0) MROFail(action, @"audit_read_failed", @"Cannot read audit metadata.");
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) MROFail(action, @"audit_encoding_invalid", @"Audit metadata is not valid UTF-8.");
        NSArray *lines = [text componentsSeparatedByString:@"\n"];
        // When seeking into a large log, discard the partial first line.
        NSUInteger first = start ? MIN(1, lines.count) : 0;
        NSSet *keys = [NSSet setWithArray:@[@"audit_id", @"action", @"rollback_of", @"path", @"tier", @"before_sha256", @"after_sha256", @"bytes_before", @"bytes_after", @"backup_available", @"at", @"code", @"operation", @"exit_code"]];
        for (NSInteger i = (NSInteger)lines.count - 1; i >= (NSInteger)first && entries.count < limit; i--) {
            NSData *line = [lines[(NSUInteger)i] dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *record = line.length ? [NSJSONSerialization JSONObjectWithData:line options:0 error:NULL] : nil;
            if (![record isKindOfClass:NSDictionary.class] || ![record[@"session_id"] isEqual:session]) continue;
            NSMutableDictionary *safe = [NSMutableDictionary dictionary];
            for (id key in keys) {
                id value = record[key];
                if ([value isKindOfClass:NSString.class]) safe[key] = MROAuditString(value, 512);
                else if ([value isKindOfClass:NSNumber.class]) safe[key] = value;
            }
            [entries addObject:safe];
        }
    }
    NSMutableDictionary *result = [MROIDs() mutableCopy];
    [result addEntriesFromDictionary:@{@"protocol": @3, @"ok": @YES, @"action": action, @"stage": @"bounded_session_audit", @"entries": entries}];
    MROEmit(result, 0);
}

static void *LeaseMonitor(void *unused) {
    (void)unused;
    char byte = 0; ssize_t n;
    do { n = read(STDIN_FILENO, &byte, 1); } while (n < 0 && errno == EINTR);
    MRORevokeActiveChild();
    _exit(125);
    return NULL;
}

static NSData *ConsumeFramedRequest(NSString *action) {
    unsigned char *bytes = NULL; size_t size = 0;
    int error = MinisHelperReadRequestFrame(MINIS_HELPER_REQUEST_FD, &bytes, &size);
    if (error != 0) {
        Fail(action, error == EOVERFLOW ? @"request_too_large" : @"request_pipe_failed",
             [NSString stringWithFormat:@"Request pipe failed: %s", strerror(error)]);
    }
    NSData *data = [NSData dataWithBytesNoCopy:bytes length:size freeWhenDone:YES];
    NSError *parseError = nil;
    NSDictionary *object = [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError];
    if (![object isKindOfClass:NSDictionary.class]) Fail(action, @"invalid_json", @"Request frame is not a JSON object.");
    return data;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        // argv carries only the allowlisted verb; the request body arrives on FD 3.
        if (argc != 2 || !argv[1]) return 64;
        NSString *action = [NSString stringWithUTF8String:argv[1]];
        NSSet *allowed = [NSSet setWithArray:@[@"identity", @"read", @"write", @"rollback", @"root_command", @"system_access_audit"]];
        if (![allowed containsObject:action]) Fail(action, @"action_denied", @"Action is not allowlisted.");
        if (!MinisHelperAwaitLaunchPermit(STDIN_FILENO)) return 125;
        unsigned alarmSeconds = [action isEqualToString:@"root_command"] ? 40 : 20;
        alarm(alarmSeconds);
        pthread_t monitor;
        if (pthread_create(&monitor, NULL, LeaseMonitor, NULL) != 0) Fail(action, @"lease_failed", @"Cannot monitor parent lease.");
        pthread_detach(monitor);
        // Identity is a read-only process probe. It must not depend on request
        // path/owner/JSON checks, otherwise a staging error masquerades as a
        // persona failure. File verbs still require every request check below.
        ExecutionStage = @"identity";
        if ([action isEqualToString:@"identity"]) DoIdentity(action);
        ExecutionStage = @"request_validation";
        NSData *body = ConsumeFramedRequest(action);
        NSError *error = nil;
        NSDictionary *request = [NSJSONSerialization JSONObjectWithData:body options:0 error:&error];
        if (![request isKindOfClass:NSDictionary.class]) Fail(action, @"invalid_json", @"Request is not a JSON object.");
        NSNumber *requestProtocol = [request[@"protocol"] isKindOfClass:NSNumber.class] ? request[@"protocol"] : nil;
        BOOL extended = [@[@"root_command", @"system_access_audit"] containsObject:action];
        if (![request[@"action"] isEqual:action] ||
            !([requestProtocol isEqual:@PROTOCOL_VERSION] || (extended && [requestProtocol isEqual:@3])))
            Fail(action, @"protocol_mismatch", @"Request protocol/action mismatch.");
        ExecutionStage = @"root_validation";
        if (getuid() != 0 || geteuid() != 0 || getgid() != 0 || getegid() != 0)
            Fail(action, @"root_not_verified", @"Helper did not receive real root identity.");
        ExecutionStage = action;
        if ([action isEqualToString:@"read"]) DoRead(request, action);
        if ([action isEqualToString:@"write"]) DoWrite(request, StateBase(action), action);
        if ([action isEqualToString:@"rollback"]) DoRollback(request, StateBase(action), action);
        if ([action isEqualToString:@"root_command"]) MRORootCommand(request);
        if ([action isEqualToString:@"system_access_audit"]) DoSystemAccessAudit(request);
        Fail(action, @"action_denied", @"Action is not implemented.");
    }
}
