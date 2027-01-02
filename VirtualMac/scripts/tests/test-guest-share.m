// The iPad side for test-guest-share-extension.sh: the real VZGuestShare.m with
// a fake share sheet. usage: host <log> <folder>...
// <log>.mode, if present, names an error to answer with, "cancel", or "silent".
#import "VZGuestShare.h"
#include <signal.h>

static NSString *gLog;

static void note(NSString *line)
{
    FILE *file = fopen(gLog.fileSystemRepresentation, "a");
    fprintf(file, "%s\n", line.UTF8String);
    fclose(file);
}

NSString *VZPresentGuestShareSheet(NSArray<NSURL *> *items, void (^completion)(BOOL))
{
    NSString *mode = [NSString stringWithContentsOfFile:
        [gLog stringByAppendingString:@".mode"] encoding:NSUTF8StringEncoding error:NULL];
    for (NSURL *item in items)
        note([NSString stringWithFormat:@"item %@ %llu", item.lastPathComponent,
            [NSFileManager.defaultManager attributesOfItemAtPath:item.path error:NULL].fileSize]);
    if (mode && ![mode isEqualToString:@"cancel"]) return mode;
    BOOL sent = !mode;
    void (^done)(BOOL) = [[completion copy] autorelease];
    dispatch_async(dispatch_get_main_queue(), ^{ done(sent); });
    return nil;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        gLog = [@(argv[1]) retain];
        NSMutableArray *folders = [NSMutableArray array];
        for (int i = 2; i < argc; i++) [folders addObject:@(argv[i])];
        VZGuestShareStart(folders);
        signal(SIGTERM, SIG_IGN);
        dispatch_source_t stop = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL,
            SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(stop, ^{ VZGuestShareStop(); exit(0); });
        dispatch_resume(stop);
        [NSRunLoop.mainRunLoop run];  // like the app: main queue, main thread
    }
    return 0;
}
