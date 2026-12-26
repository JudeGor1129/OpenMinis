#ifndef MINIS_BOOTSTRAP_PATH_H
#define MINIS_BOOTSTRAP_PATH_H

#import <Foundation/Foundation.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

static inline BOOL MinisPathUnder(NSString *path, NSString *base) {
    return path && base && ([path isEqualToString:base] || [path hasPrefix:[base stringByAppendingString:@"/"]]);
}

static inline NSString *MinisCanonicalPath(NSString *path) {
    if (!path.length) return nil;
    char resolved[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, resolved)) return nil;
    return [NSString stringWithUTF8String:resolved];
}

static inline BOOL MinisValidRootHideName(NSString *name) {
    if (![name hasPrefix:@".jbroot-"] || name.length != 32) return NO;
    NSString *suffix = [name substringFromIndex:8];
    if (suffix.length != 24) return NO;
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"];
    return [suffix rangeOfCharacterFromSet:[hex invertedSet]].location == NSNotFound;
}

static inline NSString *MinisBootstrapRootForMode(NSString *mode, NSString *executablePath) {
    if ([mode isEqualToString:@"rootless"]) return MinisCanonicalPath(@"/var/jb");
    if (![mode isEqualToString:@"roothide"]) return nil;
    NSString *executable = MinisCanonicalPath(executablePath);
    if (!executable.length) return nil;
    NSString *link = [executable.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".jbroot"];
    struct stat linkStat;
    if (lstat(link.fileSystemRepresentation, &linkStat) != 0 || !S_ISLNK(linkStat.st_mode)) return nil;
    NSString *root = MinisCanonicalPath(link);
    if (!root.length || !MinisValidRootHideName(root.lastPathComponent)) return nil;
    NSString *parent = root.stringByDeletingLastPathComponent;
    if (![parent isEqualToString:@"/var/containers/Bundle/Application"] &&
        ![parent isEqualToString:@"/private/var/containers/Bundle/Application"]) return nil;
    struct stat rootStat;
    if (lstat(root.fileSystemRepresentation, &rootStat) != 0 || !S_ISDIR(rootStat.st_mode) ||
        rootStat.st_uid != 0 || (rootStat.st_mode & (S_IWGRP | S_IWOTH)) != 0) return nil;
    return root;
}

static inline NSString *MinisStateDirectoryForBootstrap(NSString *root) {
    return root.length ? [root stringByAppendingPathComponent:@"var/tmp/MinisSystemAccess"] : nil;
}

// Rootless jailbreak paths use /var/jb. RootHide paths use the selected
// random bootstrap; /rootfs/... explicitly addresses the original system.
static inline NSString *MinisSystemAccessPhysicalPath(NSString *logical, NSString *mode, NSString *root) {
    if (!logical.length || !root.length || ![logical hasPrefix:@"/"] || [logical hasSuffix:@"/"] ||
        [logical containsString:@"//"] ||
        [logical rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [logical.pathComponents containsObject:@"."] || [logical.pathComponents containsObject:@".."]) return nil;
    if ([mode isEqualToString:@"rootless"]) {
        if ([logical isEqualToString:@"/rootfs"] || MinisPathUnder(logical, @"/rootfs")) return nil;
        if ([logical isEqualToString:@"/var/jb"] || MinisPathUnder(logical, @"/var/jb"))
            return [root stringByAppendingString:[logical substringFromIndex:7]];
        return logical;
    }
    if ([mode isEqualToString:@"roothide"]) {
        if ([logical isEqualToString:@"/rootfs"] || MinisPathUnder(logical, @"/var/jb")) return nil;
        if (MinisPathUnder(logical, @"/rootfs")) return [logical substringFromIndex:7];
        if ([logical isEqualToString:@"/"]) return nil;
        return [root stringByAppendingString:logical];
    }
    return nil;
}

#endif
