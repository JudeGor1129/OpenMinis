#import <Foundation/Foundation.h>
#import "ISHShellExecutor.h"
#include "ISHShellOutputCapture.inc"
#include <assert.h>
#include <stdio.h>

static void appendRepeated(ISHShellOutputCapture *capture, NSUInteger chunks, BOOL isStdErr) {
    NSString *chunk = [@"编译🧪✓\n" stringByPaddingToLength:4096 withString:@"." startingAtIndex:0];
    for (NSUInteger i = 0; i < chunks; ++i) {
        @autoreleasepool { [capture append:chunk isStdErr:isStdErr]; }
    }
}

int main(void) {
    @autoreleasepool {
        NSString *name = [@"minis-capture-test-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSURL *dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name] isDirectory:YES];
        assert([NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:nil error:NULL]);
        NSURL *target = [dir URLByAppendingPathComponent:@"log.txt"];
        @try {
            ISHShellOutputCapture *shortRun = [[ISHShellOutputCapture alloc] initWithArchiveEnabled:YES];
            [shortRun append:@"编译 🧪\n最后一行" isStdErr:NO];
            [shortRun append:@"warning\n" isStdErr:YES];
            ISHShellCapturedOutput *result = [shortRun seal];
            assert([result.output isEqualToString:@"编译 🧪\n最后一行"]);
            assert([result.errorOutput isEqualToString:@"warning\n"]);
            assert(!result.truncated && result.transcripts.count == 0);
            [shortRun append:@"too late" isStdErr:NO];
            assert([shortRun seal] == result);

            // Privacy or injected environment: cap preview, never spool.
            ISHShellOutputCapture *privateRun = [[ISHShellOutputCapture alloc] initWithArchiveEnabled:NO];
            [privateRun append:@"START\n" isStdErr:NO];
            appendRepeated(privateRun, 12, NO);
            [privateRun append:@"\nLAST 🧪" isStdErr:NO];
            result = [privateRun seal];
            assert(result.truncated && result.transcripts.count == 0);
            assert([result.output hasPrefix:@"START\n"] && [result.output hasSuffix:@"\nLAST 🧪"]);
            assert([result.output lengthOfBytesUsingEncoding:NSUTF8StringEncoding] < 33000);

            // Eligible overflow archives every decoded byte, exactly once.
            ISHShellOutputCapture *archived = [[ISHShellOutputCapture alloc] initWithArchiveEnabled:YES];
            NSMutableString *expected = [NSMutableString stringWithString:@"first\n"];
            [archived append:expected isStdErr:YES];
            NSString *line = [@"🧪" stringByPaddingToLength:1500 withString:@"x" startingAtIndex:0];
            for (int i = 0; i < 24; ++i) { [archived append:line isStdErr:YES]; [expected appendString:line]; }
            [archived append:@"last" isStdErr:YES];
            [expected appendString:@"last"];
            [archived noteEOF:YES];
            result = [archived seal];
            assert(result.truncated && result.transcripts.count == 1);
            ISHShellTranscript *transcript = result.transcripts.firstObject;
            assert(transcript.isStdErr && transcript.complete);
            assert([transcript exportToURL:target]);
            assert(![transcript exportToURL:target]); // refuses to overwrite
            assert([[[NSString alloc] initWithContentsOfURL:target encoding:NSUTF8StringEncoding error:NULL] isEqualToString:expected]);
            assert([NSFileManager.defaultManager removeItemAtURL:target error:NULL]);
            assert(![transcript exportToURL:[dir URLByAppendingPathComponent:@"missing/subpath.txt"]]);

            // A forced seal without EOF is labelled partial.
            ISHShellOutputCapture *timeout = [[ISHShellOutputCapture alloc] initWithArchiveEnabled:YES];
            appendRepeated(timeout, 10, NO);
            [timeout append:@"\nlast before stop" isStdErr:NO];
            result = [timeout seal];
            assert(result.truncated && !result.transcripts.firstObject.complete);
            assert([result.output hasSuffix:@"last before stop"]);

            ISHShellOutputCapture *flood = [[ISHShellOutputCapture alloc] initWithArchiveEnabled:YES];
            appendRepeated(flood, 2200, NO);
            [flood noteEOF:NO];
            result = [flood seal];
            assert(result.transcripts.count == 1 && !result.transcripts.firstObject.complete);
            assert([result.transcripts.firstObject exportToURL:target]);
            NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:target.path error:NULL];
            assert([attrs fileSize] <= ISHTranscriptLimit && [attrs fileSize] >= ISHTranscriptLimit - 3);
        } @finally {
            [NSFileManager.defaultManager removeItemAtURL:dir error:NULL];
        }
    }
    puts("PASS: bounded streams, Unicode, EOF, private capture, archive limits and failure paths");
    return 0;
}
