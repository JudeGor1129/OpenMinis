#ifndef MINIS_JAILBREAK_ENVIRONMENT_H
#define MINIS_JAILBREAK_ENVIRONMENT_H
#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
NS_ASSUME_NONNULL_BEGIN
static inline BOOL JBUnder(NSString *p, NSString *r) { return [p isEqualToString:r] || [p hasPrefix:[r stringByAppendingString:@"/"]]; }
static inline BOOL JBBrand(const char * _Nullable n) {
    if (!n || strlen(n) != 24 || strncmp(n, ".jbroot-", 8)) return NO;
    for (size_t i = 8; i < 24; i++) {
        char c = n[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return NO;
    }
    char *end = NULL; unsigned long long v = strtoull(n + 8, &end, 16);
    if (!end || *end) return NO;
    unsigned char c = (v >> 8) ^ (v >> 16) ^ (v >> 24) ^ (v >> 32) ^ (v >> 40) ^ (v >> 48) ^ (v >> 56);
    return c == (unsigned char)v;
}
static inline NSString * _Nullable JBReal(NSString *p) { char b[PATH_MAX]; return p.length && realpath(p.fileSystemRepresentation, b) ? [NSString stringWithUTF8String:b] : nil; }
static inline BOOL JBDir(NSString *p) { struct stat s; return p && lstat(p.fileSystemRepresentation, &s) == 0 && S_ISDIR(s.st_mode) && !S_ISLNK(s.st_mode); }
static inline BOOL JBMarker(NSString *p) {
    for (NSString *n in @[@".bootstrapped", @".thebootstrapped", @".installed_dopamine"]) {
        struct stat s; NSString *f = [p stringByAppendingPathComponent:n];
        if (lstat(f.fileSystemRepresentation, &s) == 0 && !S_ISLNK(s.st_mode) && (S_ISREG(s.st_mode) || S_ISDIR(s.st_mode))) return YES;
    }
    return NO;
}
static inline NSString * _Nullable JBRoot(void) {
    NSMutableArray *found = [NSMutableArray array]; NSString *parent = @"/var/containers/Bundle/Application";
    DIR *d = opendir(parent.fileSystemRepresentation);
    if (d) { struct dirent *e; while ((e = readdir(d))) if (JBBrand(e->d_name)) {
        NSString *candidate = [parent stringByAppendingPathComponent:[NSString stringWithUTF8String:e->d_name]];
        struct stat lst;
        if (lstat(candidate.fileSystemRepresentation, &lst) || !S_ISDIR(lst.st_mode) || S_ISLNK(lst.st_mode) ||
            lst.st_uid != 0 || lst.st_gid != 0 || (lst.st_mode & 022)) continue;
        NSString *p = JBReal(candidate);
        if (JBDir(p) && JBMarker(p) && ![found containsObject:p]) [found addObject:p];
    } closedir(d); }
    if (found.count == 1) return found.firstObject;
    if (found.count > 1) return nil;
    struct stat lst;
    BOOL linkExists = lstat("/var/jb", &lst) == 0;
    if (!linkExists && errno != ENOENT) return nil;
    if (linkExists && !S_ISLNK(lst.st_mode) &&
        (!S_ISDIR(lst.st_mode) || lst.st_uid != 0 || (lst.st_mode & 022))) return nil;
    NSString *p = JBReal(@"/var/jb");
    if (!JBDir(p)) return nil;
    if (lstat(p.fileSystemRepresentation, &lst) || S_ISLNK(lst.st_mode) ||
        lst.st_uid != 0 || (lst.st_mode & 022)) return nil;
    // Classic rootless commonly exposes /var/jb as a symlink into preboot.
    // Accept only that known bootstrap location; never follow an arbitrary
    // /var/jb link supplied by an app or another writable directory.
    if (linkExists) {
        struct stat linkStat;
        if (lstat("/var/jb", &linkStat) == 0 && S_ISLNK(linkStat.st_mode) &&
            !JBUnder(p, @"/private/preboot")) return nil;
    }
    return p;
}
static inline NSString * _Nullable JBRootName(NSString *r) { NSString *n = r.lastPathComponent; return JBBrand(n.UTF8String) ? n : nil; }
static inline NSString * _Nullable JBSecondary(NSString *r) {
    NSString *n = JBRootName(r); if (!n) return nil;
    NSString *candidate = [@"/var/mobile/Containers/Shared/AppGroup" stringByAppendingPathComponent:n];
    struct stat lst;
    if (lstat(candidate.fileSystemRepresentation, &lst) || S_ISLNK(lst.st_mode) ||
        !S_ISDIR(lst.st_mode) || lst.st_uid != 0 || lst.st_gid != 0 || (lst.st_mode & 022)) return nil;
    NSString *p = JBReal(candidate);
    NSString *marker = [candidate stringByAppendingPathComponent:@".jbroot"];
    struct stat markerStat;
    NSString *markerRoot = lstat(marker.fileSystemRepresentation, &markerStat) == 0 && S_ISLNK(markerStat.st_mode) ? JBReal(marker) : nil;
    return JBDir(p) && markerRoot && [markerRoot isEqualToString:r] ? p : nil;
}
static inline NSString * _Nullable JBPhysical(NSString *p) {
    if (![p isKindOfClass:NSString.class] || !p.isAbsolutePath) return nil;
    NSString *r = JBRoot(); if (!r) return nil;
    return ([p isEqualToString:@"/var/jb"] || [p hasPrefix:@"/var/jb/"])
        ? [r stringByAppendingString:[p substringFromIndex:7]] : p;
}
static inline NSString * _Nullable JBLogical(NSString *p) {
    if (![p isKindOfClass:NSString.class] || !p.isAbsolutePath) return nil;
    NSString *r = JBRoot(); if (!r) return nil;
    if ([p isEqualToString:@"/var/jb"] || [p hasPrefix:@"/var/jb/"]) return p;
    if (JBUnder(p, r)) return [@"/var/jb" stringByAppendingString:[p substringFromIndex:r.length]];
    NSString *s = JBSecondary(r);
    if (s && JBUnder(p, s)) { NSString *tail = [p substringFromIndex:s.length];
        if ([tail isEqualToString:@"/var"] || [tail hasPrefix:@"/var/"]) return [@"/var/jb" stringByAppendingString:tail];
        return [@"/var/jb/var" stringByAppendingString:tail];
    }
    return p;
}
static inline BOOL JBInsideRoot(NSString *p, NSString *r) {
    if (JBUnder(p, r)) return YES;
    NSString *s = JBSecondary(r); return s && JBUnder(p, s);
}
static inline NSString * _Nullable JBStateForMode(BOOL create) {
    NSString *root = JBRoot();
    NSString *logical = @"/var/jb/var/tmp/MinisSystemAccess";
    NSString *physical = JBPhysical(logical);
    if (!root || !physical) return nil;
    NSString *parentReal = JBReal(physical.stringByDeletingLastPathComponent);
    if (!parentReal || !JBInsideRoot(parentReal, root)) return nil;
    int parentFD = open(parentReal.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (parentFD < 0) return nil;
    struct stat parentStat, stateStat;
    if (fstat(parentFD, &parentStat) || !S_ISDIR(parentStat.st_mode) || parentStat.st_uid != 0) {
        close(parentFD);
        return nil;
    }
    const char *name = physical.lastPathComponent.fileSystemRepresentation;
    if (create) {
        if (mkdirat(parentFD, name, 0700) != 0 && errno != EEXIST) { close(parentFD); return nil; }
    }
    int fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    close(parentFD);
    if (fd < 0 || fstat(fd, &stateStat) || !S_ISDIR(stateStat.st_mode) ||
        (stateStat.st_mode & 0777) != 0700 ||
        !((stateStat.st_uid == 0 && stateStat.st_gid == 0) || (stateStat.st_uid == 501 && stateStat.st_gid == 501))) {
        if (fd >= 0) close(fd);
        return nil;
    }
    // Legacy state was created by the unprivileged app. Promote it only on
    // write/rollback entry; read-only audit never changes ownership.
    if (create && stateStat.st_uid != 0) {
        if (fchown(fd, 0, 0) != 0 || fchmod(fd, 0700) != 0 ||
            fstat(fd, &stateStat) || stateStat.st_uid != 0 || stateStat.st_gid != 0 || (stateStat.st_mode & 077)) {
            close(fd);
            return nil;
        }
    }
    close(fd);
    NSString *real = [parentReal stringByAppendingPathComponent:[NSString stringWithUTF8String:name]];
    return JBInsideRoot(real, root) ? real : nil;
}
static inline NSString * _Nullable JBState(void) { return JBStateForMode(YES); }
static inline NSString * _Nullable JBStateExisting(void) { return JBStateForMode(NO); }
static inline NSString *JBEnvironment(void) {
    NSString *root = JBRoot(); return JBRootName(root) ? @"RootHide" : (root ? @"rootless" : @"unresolved");
}
NS_ASSUME_NONNULL_END
#endif
