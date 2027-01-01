#import "VZGuestShare.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString * const kStagingDirectory = @".VirtualMac-AirDrop";
static const NSUInteger kMaximumItems = 100;
// AirDrop may still be reading the files when the sheet reports that it is
// done, so sent files stay for a while.
static const int64_t kSentFilesLifetimeSeconds = 15 * 60;

// Main queue only.
static NSMutableDictionary<NSString *, dispatch_source_t> *gWatches;
static NSMutableSet<NSString *> *gHandled;  // request directories

static void removeItem(NSString *path)
{
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
}

static BOOL isDirectory(NSString *path)
{
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 &&
        S_ISDIR(info.st_mode);
}

// Regular files only: a symbolic link made by macOS would otherwise be followed
// on the iPad's file system.
static NSArray<NSURL *> *regularFiles(NSString *directory)
{
    NSMutableArray *items = [NSMutableArray array];
    NSArray *names = [[NSFileManager.defaultManager
        contentsOfDirectoryAtPath:directory error:NULL]
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *name in names) {
        NSString *path = [directory stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0 ||
            !S_ISREG(info.st_mode))
            return nil;
        [items addObject:[NSURL fileURLWithPath:path isDirectory:NO]];
    }
    return items;
}

// Returns an error code, or nil once the share sheet is opening.
static NSString *openRequest(NSString *directory)
{
    if (!isDirectory(directory)) return @"bad_request";
    NSArray<NSURL *> *items = regularFiles(directory);
    if (!items.count) return @"bad_request";
    if (items.count > kMaximumItems) return @"too_many_items";
    return VZPresentGuestShareSheet(items, ^(BOOL sent) {
        int64_t delay = sent ? kSentFilesLifetimeSeconds : 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                delay * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            removeItem(directory);
            // The VM stopped in the meantime, so the folder can go too.
            NSString *staging = directory.stringByDeletingLastPathComponent;
            if (!gWatches[staging]) rmdir(staging.fileSystemRepresentation);
        });
    });
}

static void scan(NSString *staging)
{
    for (NSString *name in [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:staging error:NULL]) {
        // Only the canonical spelling of a UUID is a request.
        NSUUID *identifier = [[[NSUUID alloc] initWithUUIDString:name]
            autorelease];
        NSString *directory = [staging stringByAppendingPathComponent:name];
        if (![identifier.UUIDString isEqualToString:name] ||
            [gHandled containsObject:directory])
            continue;
        [gHandled addObject:directory];
        NSString *failure = openRequest(directory);
        printf("[GuestShare] request result=%s\n",
               failure.UTF8String ?: "presented");
        if (failure) removeItem(directory);
        // Atomic, so macOS never reads half a reply.
        [(failure ?: @"ok") writeToFile:
            [directory stringByAppendingPathExtension:@"reply"]
            atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static void stopWatching(void)
{
    for (NSString *staging in gWatches) {
        dispatch_source_cancel(gWatches[staging]);
        // Files that AirDrop may still be reading remove themselves.
        for (NSString *name in [NSFileManager.defaultManager
                contentsOfDirectoryAtPath:staging error:NULL]) {
            NSString *path = [staging stringByAppendingPathComponent:name];
            if (![gHandled containsObject:path]) removeItem(path);
        }
        rmdir(staging.fileSystemRepresentation);
    }
    [gWatches removeAllObjects];
    [gHandled removeAllObjects];
}

static void onMain(dispatch_block_t block)
{
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

void VZGuestShareStart(NSArray<NSString *> *folders)
{
    onMain(^{
        if (!gWatches) {
            gWatches = [[NSMutableDictionary alloc] init];
            gHandled = [[NSMutableSet alloc] init];
        }
        stopWatching();
        for (NSString *folder in folders) {
            NSString *staging = [folder
                stringByAppendingPathComponent:kStagingDirectory];
            if (gWatches[staging]) continue;
            // Left over if the app was closed while a VM was running. Making
            // it again also rules out a symbolic link.
            removeItem(staging);
            const char *path = staging.fileSystemRepresentation;
            if (mkdir(path, 0777) != 0) continue;
            (void)chmod(path, 0777);  // whatever the umask is
            int descriptor = open(path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC);
            if (descriptor < 0) {
                rmdir(path);
                continue;
            }
            dispatch_source_t source = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)descriptor,
                DISPATCH_VNODE_WRITE, dispatch_get_main_queue());
            dispatch_source_set_event_handler(source, ^{ scan(staging); });
            dispatch_source_set_cancel_handler(source, ^{ close(descriptor); });
            gWatches[staging] = source;
            dispatch_resume(source);
            dispatch_release(source);  // retained by gWatches
        }
        printf("[GuestShare] watching folders=%lu\n",
               (unsigned long)gWatches.count);
    });
}

void VZGuestShareStop(void)
{
    onMain(^{ stopWatching(); });
}
