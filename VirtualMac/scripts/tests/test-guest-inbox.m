// Receiving files, both halves: the iPad's VZGuestInbox.m and the real macOS
// VMAirDropInbox.m, joined by a folder. Needs no iPad or VM.
// usage: test-guest-inbox <scratch folder>   (see test-guest-inbox.sh)
#import "VMAirDropInbox.h"
#import "VZGuestInbox.h"
#include <sys/stat.h>
#include <sys/xattr.h>

static NSString *T;
static int passed;
static NSString *at(NSString *path) { return [T stringByAppendingPathComponent:path]; }
static BOOL exists(NSString *path)
{
    struct stat info;
    return lstat(at(path).fileSystemRepresentation, &info) == 0;
}
static NSString *text(NSString *path)
{
    return [NSString stringWithContentsOfFile:at(path) encoding:NSUTF8StringEncoding error:NULL];
}
static void put(NSString *path, NSString *contents)
{
    [NSFileManager.defaultManager createDirectoryAtPath:at(path).stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:NULL];
    [contents writeToFile:at(path) atomically:NO encoding:NSUTF8StringEncoding error:NULL];
}
static void check(NSString *name, BOOL ok)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", name.UTF8String);
    if (!ok) exit(1);
    passed++;
}
static BOOL waitFor(BOOL (^done)(void))
{
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!done() && limit.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    return done();
}
static NSError *import(NSString *path, BOOL movable)
{
    __block BOOL finished = NO;
    __block NSError *result = nil;
    VZGuestInboxImport(at(@"support"), [NSURL fileURLWithPath:at(path)], movable, ^(NSError *error) {
        result = [error retain];
        finished = YES;
    });
    check(@"  import answers", waitFor(^{ return finished; }));
    return result;
}

int main(int argc, char **argv)
{
    (void)argc;
    @autoreleasepool {
        T = [@(argv[1]) retain];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *name in @[@"support", @"transfer", @"Downloads", @"other"])
            [files createDirectoryAtPath:at(name) withIntermediateDirectories:YES attributes:nil error:NULL];

        put(@"src/a file.txt", @"first");
        check(@"a file is taken without a VM", !import(@"src/a file.txt", YES));
        check(@"the app's own copy is moved", !exists(@"src/a file.txt"));
        check(@"and waits", VZGuestInboxIsWaiting(at(@"support")));
        put(@"src/a file.txt", @"second");
        check(@"another with the same name", !import(@"src/a file.txt", NO));
        check(@"someone else's file stays", exists(@"src/a file.txt"));

        VZGuestInboxOpen(at(@"support"), at(@"transfer"));
        check(@"starting a VM hands both over", !VZGuestInboxIsWaiting(at(@"support")));
        check(@"nothing in Downloads yet", ![files contentsOfDirectoryAtPath:at(@"Downloads") error:NULL].count);
        VMAirDropInboxStart();
        check(@"both arrive", waitFor(^{ return (BOOL)(exists(@"Downloads/a file.txt") && exists(@"Downloads/a file 2.txt")); }));
        NSSet *contents = [NSSet setWithObjects:text(@"Downloads/a file.txt"), text(@"Downloads/a file 2.txt"), nil];
        check(@"with their contents", [contents isEqual:[NSSet setWithObjects:@"first", @"second", nil]]);
        check(@"the inbox is removed", waitFor(^{ return (BOOL)!exists(@"transfer/.VirtualMac-Inbox"); }));
        check(@"marked as from elsewhere", getxattr(at(@"Downloads/a file.txt").fileSystemRepresentation,
            "com.apple.quarantine", NULL, 0, 0, 0) > 0);

        put(@"Downloads/keep.zip", @"mine");
        put(@"src/keep.zip", @"theirs");
        (void)chmod(at(@"src/keep.zip").fileSystemRepresentation, 0400);
        check(@"a file while the VM runs", !import(@"src/keep.zip", NO));
        check(@"arrives under another name", waitFor(^{ return exists(@"Downloads/keep 2.zip"); }));
        check(@"replacing nothing", [text(@"Downloads/keep.zip") isEqual:@"mine"]);

        NSMutableData *big = [NSMutableData dataWithLength:64 << 20];
        arc4random_buf(big.mutableBytes, big.length);
        [big writeToFile:at(@"src/big.bin") atomically:NO];
        check(@"a large file", !import(@"src/big.bin", YES));
        check(@"arrives whole", waitFor(^{ return exists(@"Downloads/big.bin"); }) &&
            [[NSData dataWithContentsOfFile:at(@"Downloads/big.bin")] isEqual:big]);

        [files createDirectoryAtPath:at(@"src/folder") withIntermediateDirectories:YES attributes:nil error:NULL];
        check(@"a folder is refused", import(@"src/folder", NO) != nil);
        (void)symlink("/etc/hosts", at(@"src/link").fileSystemRepresentation);
        check(@"a link is refused", import(@"src/link", YES) != nil);
        check(@"a missing file is refused", import(@"src/none", NO) != nil);
        check(@"refused files leave nothing", ![files contentsOfDirectoryAtPath:at(@"support/.AirDrop") error:NULL].count);

        // macOS can write to the transfer folder. A link there must not lead
        // the iPad anywhere else.
        (void)symlink(at(@"other").fileSystemRepresentation, at(@"transfer/.VirtualMac-Inbox").fileSystemRepresentation);
        put(@"src/b.txt", @"b");
        check(@"a file with a link in the way", !import(@"src/b.txt", YES));
        check(@"keeps waiting", VZGuestInboxIsWaiting(at(@"support")));
        check(@"and doesn't follow it", ![files contentsOfDirectoryAtPath:at(@"other") error:NULL].count);
        (void)unlink(at(@"transfer/.VirtualMac-Inbox").fileSystemRepresentation);
        VZGuestInboxOpen(at(@"support"), at(@"transfer"));
        check(@"and arrives at the next start", waitFor(^{ return exists(@"Downloads/b.txt"); }));

        VZGuestInboxClose();
        put(@"src/c.txt", @"c");
        check(@"after the VM stops", !import(@"src/c.txt", YES));
        check(@"files wait again", VZGuestInboxIsWaiting(at(@"support")) && !exists(@"transfer/.VirtualMac-Inbox"));

        // A full or locked Downloads must not lose the file.
        (void)chmod(at(@"Downloads").fileSystemRepresentation, 0500);
        VZGuestInboxOpen(at(@"support"), at(@"transfer"));
        (void)waitFor(^{ return NO; });
        (void)chmod(at(@"Downloads").fileSystemRepresentation, 0700);
        NSArray *left = [files subpathsOfDirectoryAtPath:at(@"transfer/.VirtualMac-Inbox") error:NULL];
        check(@"a file that can't be saved is kept", [left.lastObject hasSuffix:@"/c.txt"]);
        check(@"no partial files in Downloads", ![[[files contentsOfDirectoryAtPath:at(@"Downloads") error:NULL]
            componentsJoinedByString:@"/"] containsString:@".VirtualMac-"]);
        printf("PASS %d checks\n", passed);
    }
    return 0;
}
