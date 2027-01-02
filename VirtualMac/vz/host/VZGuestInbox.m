#import "VZGuestInbox.h"

#include <copyfile.h>
#include <fcntl.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString * const kWaitingDirectory = @".AirDrop";
static const char * const kInboxName = ".VirtualMac-Inbox";

// The transfer folder, held open: macOS can write to it, so its contents are
// reached from here without following links it may have left. Main thread only.
static int gTransferFolder = -1;

static dispatch_queue_t importQueue(void)
{
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.mac.virtual.guest-inbox",
                                      DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSString *waitingDirectory(NSString *supportFolder)
{
    return [supportFolder stringByAppendingPathComponent:kWaitingDirectory];
}

static NSArray<NSString *> *waitingNames(NSString *supportFolder)
{
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:waitingDirectory(supportFolder) error:NULL])
        if ([[[[NSUUID alloc] initWithUUIDString:name] autorelease].UUIDString
                isEqualToString:name])
            [names addObject:name];
    return names;
}

// Returns 0 or an errno.
static int handOver(const char *source, const char *name)
{
    // macOS removes the inbox when it is empty, maybe just after it was made.
    for (int attempt = 0; attempt < 5; attempt++) {
        if (mkdirat(gTransferFolder, kInboxName, 0777) == 0)
            (void)fchmodat(gTransferFolder, kInboxName, 0777,
                           AT_SYMLINK_NOFOLLOW);
        int inbox = openat(gTransferFolder, kInboxName,
                           O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (inbox < 0) {
            if (errno == ENOENT) continue;
            return errno;
        }
        int failure = renameat(AT_FDCWD, source, inbox, name) ? errno : 0;
        close(inbox);
        if (failure != ENOENT) return failure;
    }
    return ENOENT;
}

static void handOverWaiting(NSString *supportFolder)
{
    if (gTransferFolder < 0) return;
    for (NSString *name in waitingNames(supportFolder)) {
        NSString *path = [waitingDirectory(supportFolder)
            stringByAppendingPathComponent:name];
        int failure = handOver(path.fileSystemRepresentation, name.UTF8String);
        printf("[GuestInbox] handed over result=%d\n", failure);
    }
}

void VZGuestInboxOpen(NSString *supportFolder, NSString *transferFolder)
{
    VZGuestInboxClose();
    gTransferFolder = open(transferFolder.fileSystemRepresentation,
                           O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    printf("[GuestInbox] open result=%d\n", gTransferFolder < 0 ? errno : 0);
    handOverWaiting(supportFolder);
}

void VZGuestInboxClose(void)
{
    if (gTransferFolder >= 0) close(gTransferFolder);
    gTransferFolder = -1;
}

BOOL VZGuestInboxIsWaiting(NSString *supportFolder)
{
    return waitingNames(supportFolder).count > 0;
}

// Returns 0 or an errno. Regular files only, and never through a link.
static int takeFile(const char *source, const char *target, BOOL movable)
{
    struct stat info;
    if (lstat(source, &info) != 0) return errno;
    if (S_ISDIR(info.st_mode)) return EISDIR;
    if (!S_ISREG(info.st_mode)) return EINVAL;
    if (!movable || rename(source, target) != 0) {
        // A clone takes no time and no space, but works on one volume only.
        if (clonefile(source, target, CLONE_NOFOLLOW | CLONE_NOOWNERCOPY) != 0 &&
            copyfile(source, target, NULL,
                     COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC) != 0)
            return errno;
        if (movable) (void)unlink(source);
    }
    (void)chflags(target, 0);
    (void)chmod(target, 0644);
    return 0;
}

static NSError *importFile(NSString *supportFolder, NSURL *file, BOOL movable)
{
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *waiting = waitingDirectory(supportFolder);
    NSError *error = nil;
    if (![files createDirectoryAtPath:waiting withIntermediateDirectories:YES
                           attributes:nil error:&error])
        return error;
    // Imports run one at a time, so these are from an import that was cut off.
    for (NSString *name in [files contentsOfDirectoryAtPath:waiting error:NULL])
        if ([name.pathExtension isEqualToString:@"tmp"])
            [files removeItemAtPath:[waiting stringByAppendingPathComponent:name]
                              error:NULL];
    NSString *finished = [waiting
        stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *partial = [finished stringByAppendingPathExtension:@"tmp"];
    if (![files createDirectoryAtPath:partial withIntermediateDirectories:NO
                           attributes:nil error:&error])
        return error;
    (void)chmod(partial.fileSystemRepresentation, 0777);
    NSString *target = [partial
        stringByAppendingPathComponent:file.lastPathComponent];
    __block int failure = EIO;
    BOOL scoped = [file startAccessingSecurityScopedResource];
    if (movable) {
        failure = takeFile(file.path.fileSystemRepresentation,
                           target.fileSystemRepresentation, YES);
    } else {
        // Downloads the file first if it is only in iCloud.
        [[[[NSFileCoordinator alloc] init] autorelease]
            coordinateReadingItemAtURL:file options:0 error:&error
                            byAccessor:^(NSURL *url) {
            failure = takeFile(url.path.fileSystemRepresentation,
                               target.fileSystemRepresentation, NO);
        }];
    }
    if (scoped) [file stopAccessingSecurityScopedResource];
    if (!failure && rename(partial.fileSystemRepresentation,
                           finished.fileSystemRepresentation) != 0)
        failure = errno;
    if (!failure) return nil;
    [files removeItemAtPath:partial error:NULL];
    return error ?: [NSError errorWithDomain:NSPOSIXErrorDomain code:failure
                                    userInfo:nil];
}

void VZGuestInboxImport(NSString *supportFolder, NSURL *file, BOOL movable,
                        void (^completion)(NSError *error))
{
    dispatch_async(importQueue(), ^{
        @autoreleasepool {
            NSError *error = importFile(supportFolder, file, movable);
            printf("[GuestInbox] import result=%s\n",
                   error.localizedDescription.UTF8String ?: "ok");
            dispatch_async(dispatch_get_main_queue(), ^{
                handOverWaiting(supportFolder);
                completion(error);
            });
        }
    });
}
