// Included by ISHShellExecutor.m. Only the chat shell tool opts in.
#import "ISHShellOutputWindow.h"
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

static const size_t ISHTranscriptLimit = 8 * 1024 * 1024; // per pipe

static bool ISHWriteAll(int fd, const uint8_t *bytes, size_t count) {
    while (count) {
        ssize_t n = write(fd, bytes, count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        bytes += n;
        count -= (size_t)n;
    }
    return true;
}

static int ISHOpenPrivateTranscript(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"minis-shell-XXXXXXXX"];
    const char *template = path.fileSystemRepresentation;
    if (!template) return -1;
    char *name = strdup(template);
    if (!name) return -1;
    int fd = mkstemp(name); // 0600; no byte is written until after unlink
    if (fd >= 0) {
        int unlinked = unlink(name);
        if (unlinked != 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
            close(fd);
            fd = -1;
        }
    }
    free(name);
    return fd;
}

@implementation ISHShellTranscript {
    int _fd;
}

- (instancetype)initWithFD:(int)fd isStdErr:(BOOL)isStdErr complete:(BOOL)complete {
    if ((self = [super init])) {
        _fd = fd;
        _isStdErr = isStdErr;
        _complete = complete;
    } else {
        close(fd);
    }
    return self;
}

- (void)dealloc { if (_fd >= 0) close(_fd); }

- (BOOL)exportToURL:(NSURL *)url {
    const char *path = url.fileSystemRepresentation;
    if (!url.isFileURL || !path) return NO;
    int target = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (target < 0) return NO;
    uint8_t bytes[8192];
    off_t offset = 0;
    BOOL ok = YES;
    for (;;) {
        ssize_t n = pread(_fd, bytes, sizeof(bytes), offset);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) break;
        if (n < 0 || !ISHWriteAll(target, bytes, (size_t)n)) { ok = NO; break; }
        offset += n;
    }
    if (close(target) != 0) ok = NO;
    if (!ok) unlink(path);
    return ok;
}
@end

@interface ISHShellCapturedOutput ()
@property (nonatomic, readwrite, copy) NSString *output;
@property (nonatomic, readwrite, copy) NSString *errorOutput;
@property (nonatomic, readwrite) NSRange stdoutOmission;
@property (nonatomic, readwrite) NSRange stderrOmission;
@property (nonatomic, readwrite) BOOL truncated;
@property (nonatomic, readwrite, copy) NSArray<ISHShellTranscript *> *transcripts;
@end
@implementation ISHShellCapturedOutput
@end

static NSString *ISHWindowText(const uint8_t *bytes, size_t count) {
    // A window can start or end inside a UTF-8 scalar. The stored stream is
    // otherwise valid UTF-8, so there are at most three bytes to trim.
    while (count && (*bytes & 0xc0) == 0x80) { ++bytes; --count; }
    for (unsigned i = 0; count && i < 4; ++i, --count) {
        NSString *s = [[NSString alloc] initWithBytes:bytes length:count encoding:NSUTF8StringEncoding];
        if (s) return s;
    }
    return @"";
}

@interface ISHShellCapturePipe : NSObject
- (instancetype)initWithArchiveEnabled:(BOOL)archiveEnabled;
- (void)append:(NSString *)text;
- (void)disableArchive;
- (void)noteEOF;
- (NSString *)sealAsStdErr:(BOOL)isStdErr into:(NSMutableArray<ISHShellTranscript *> *)transcripts
                omission:(NSRange *)omission;
@end

@implementation ISHShellCapturePipe {
    ISHShellOutputWindow _window;
    int _fd;
    size_t _written;
    BOOL _archiveEnabled, _archiveFull, _sealed, _reachedEOF;
}

- (instancetype)initWithArchiveEnabled:(BOOL)archiveEnabled {
    if ((self = [super init])) { _fd = -1; _archiveEnabled = archiveEnabled; }
    return self;
}

- (void)dealloc {
    if (_fd >= 0) close(_fd);
    free(_window.bytes);
}

- (void)disableArchive {
    if (_fd >= 0) { close(_fd); _fd = -1; }
    _archiveEnabled = NO;
}

- (void)append:(NSString *)text {
    if (!text.length) return;
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8.length) return;
    const uint8_t *bytes = utf8.bytes;
    size_t count = utf8.length;
    @synchronized(self) {
        if (_sealed) return;
        if (_archiveEnabled && _fd < 0 && count > ISHOutputLimit - _window.length) {
            // Open only on overflow, while the entire prefix is still in the
            // window. No archive is exposed from this pipe until sealed.
            _fd = _window.allocationFailed ? -1 : ISHOpenPrivateTranscript();
            if (_fd < 0 || !ISHWriteAll(_fd, _window.bytes, _window.length)) {
                [self disableArchive];
            } else {
                _written = _window.length;
            }
        }
        if (_fd >= 0 && !_archiveFull) {
            size_t available = ISHTranscriptLimit - _written;
            size_t n = count;
            if (n > available) {
                n = available;
                while (n && (bytes[n] & 0xc0) == 0x80) --n;
                _archiveFull = YES;
            }
            if (ISHWriteAll(_fd, bytes, n)) _written += n;
            else [self disableArchive];
        }
        ISHOutputAppend(&_window, bytes, count);
    }
}

- (void)noteEOF {
    @synchronized(self) { _reachedEOF = YES; }
}

- (NSString *)sealAsStdErr:(BOOL)isStdErr into:(NSMutableArray<ISHShellTranscript *> *)transcripts
                omission:(NSRange *)omission {
    @synchronized(self) {
        _sealed = YES;
        bool clipped = ISHOutputIsTruncated(&_window);
        NSString *head = ISHWindowText(_window.bytes, clipped && _window.length == ISHOutputLimit
                                       ? ISHOutputHalf : _window.length);
        NSString *text = head;
        *omission = NSMakeRange(0, 0);
        if (clipped) {
            NSString *suffix = @"";
            if (_window.length == ISHOutputLimit) {
                uint8_t tail[ISHOutputHalf];
                ISHOutputCopyTail(&_window, tail);
                suffix = ISHWindowText(tail, sizeof(tail));
            }
            NSString *marker = @"\n\n[... output omitted ...]\n\n";
            *omission = NSMakeRange(head.length, marker.length);
            text = [NSString stringWithFormat:@"%@%@%@", head, marker, suffix];
        }
        if (_fd >= 0) {
            ISHShellTranscript *transcript = [[ISHShellTranscript alloc] initWithFD:_fd
                isStdErr:isStdErr complete:(!_archiveFull && _reachedEOF)];
            _fd = -1;
            if (transcript) [transcripts addObject:transcript];
        }
        free(_window.bytes);
        _window = (ISHShellOutputWindow){0};
        return text;
    }
}
@end

@implementation ISHShellOutputCapture {
    ISHShellCapturePipe *_out;
    ISHShellCapturePipe *_err;
    ISHShellCapturedOutput *_result;
}

- (instancetype)initWithArchiveEnabled:(BOOL)archiveEnabled {
    if ((self = [super init])) {
        _out = [[ISHShellCapturePipe alloc] initWithArchiveEnabled:archiveEnabled];
        _err = [[ISHShellCapturePipe alloc] initWithArchiveEnabled:archiveEnabled];
    }
    return self;
}

- (void)append:(NSString *)text isStdErr:(BOOL)isStdErr {
    [(isStdErr ? _err : _out) append:text];
}

// Called before either reader starts.
- (void)disableArchive {
    [_out disableArchive];
    [_err disableArchive];
}

- (void)noteEOF:(BOOL)isStdErr {
    [(isStdErr ? _err : _out) noteEOF];
}

- (ISHShellCapturedOutput *)seal {
    @synchronized(self) {
        if (_result) return _result;
        ISHShellCapturedOutput *result = [ISHShellCapturedOutput new];
        NSMutableArray<ISHShellTranscript *> *transcripts = [NSMutableArray arrayWithCapacity:2];
        NSRange stdoutGap, stderrGap;
        result.output = [_out sealAsStdErr:NO into:transcripts omission:&stdoutGap];
        result.errorOutput = [_err sealAsStdErr:YES into:transcripts omission:&stderrGap];
        result.stdoutOmission = stdoutGap;
        result.stderrOmission = stderrGap;
        result.truncated = stdoutGap.length > 0 || stderrGap.length > 0;
        result.transcripts = transcripts;
        _result = result;
        return result;
    }
}
@end
