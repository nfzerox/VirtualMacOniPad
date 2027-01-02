#import "VMAirDropInbox.h"
#import <UserNotifications/UserNotifications.h>

#include <copyfile.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef VM_AIRDROP_INBOX  // tests
#define VM_AIRDROP_INBOX \
    "/Volumes/My Shared Files/iPad AirDrop/.VirtualMac-Inbox"
#endif

static NSString *VML(NSString *key)
{
    return [NSBundle.mainBundle localizedStringForKey:key value:key table:nil];
}

static NSString *DownloadsDirectory(void)
{
#ifdef VM_AIRDROP_DOWNLOADS  // tests
    return @VM_AIRDROP_DOWNLOADS;
#else
    return NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory,
        NSUserDomainMask, YES).firstObject;
#endif
}

// "a.txt", "a 2.txt", ... without replacing anything.
static NSString *MoveToUniqueName(NSString *source, NSString *directory,
                                  NSString *name)
{
    NSString *target = [directory stringByAppendingPathComponent:name];
    for (int n = 2; renamex_np(source.fileSystemRepresentation,
            target.fileSystemRepresentation, RENAME_EXCL) != 0; n++) {
        if (errno != EEXIST || n > 10000) return nil;
        NSString *numbered = [NSString stringWithFormat:@"%@ %d",
            name.stringByDeletingPathExtension, n];
        if (name.pathExtension.length)
            numbered = [numbered stringByAppendingPathExtension:name.pathExtension];
        target = [directory stringByAppendingPathComponent:numbered];
    }
    return target;
}

// Returns the file in Downloads, or nil with errno set.
static NSString *Receive(NSString *file)
{
    NSString *downloads = DownloadsDirectory();
    // Copy under a hidden name, so an unfinished file never looks complete.
    NSString *partial = [downloads stringByAppendingPathComponent:
        [@".VirtualMac-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    if (copyfile(file.fileSystemRepresentation, partial.fileSystemRepresentation,
                 NULL, COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)) {
        int failure = errno;
        (void)unlink(partial.fileSystemRepresentation);
        errno = failure;
        return nil;
    }
    (void)chmod(partial.fileSystemRepresentation, 0644);
    // As with AirDrop on a Mac, so macOS checks apps before they first open.
    [[NSURL fileURLWithPath:partial isDirectory:NO] setResourceValue:@{
            (NSString *)kLSQuarantineAgentNameKey: @"iPad AirDrop",
            (NSString *)kLSQuarantineTypeKey:
                (NSString *)kLSQuarantineTypeOtherDownload,
        } forKey:NSURLQuarantinePropertiesKey error:NULL];
    NSString *target = MoveToUniqueName(partial, downloads,
                                        file.lastPathComponent);
    if (!target) {
        int failure = errno;
        (void)unlink(partial.fileSystemRepresentation);
        errno = failure;
    }
    return target;
}

@interface VMAirDropInbox : NSObject <UNUserNotificationCenterDelegate> {
    BOOL _busy;
    NSMutableSet<NSString *> *_failed;
}
@end

@implementation VMAirDropInbox

- (instancetype)init
{
    if ((self = [super init])) {
        _failed = [[NSMutableSet alloc] init];
        // Changes made on the iPad send no file events to macOS. The inbox only
        // exists while it holds files, so looking for it is enough, and doesn't
        // make macOS ask about access before there is anything to receive.
        NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:2 target:self
            selector:@selector(look:) userInfo:nil repeats:YES];
        timer.tolerance = 1;
    }
    return self;
}

- (void)dealloc
{
    [_failed release];
    [super dealloc];
}

- (void)look:(NSTimer *)timer
{
    (void)timer;
    struct stat info;
    if (_busy || lstat(VM_AIRDROP_INBOX, &info) != 0 || !S_ISDIR(info.st_mode))
        return;
    _busy = YES;
    NSSet *skip = [[_failed copy] autorelease];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSMutableArray *received = [NSMutableArray array];
            NSMutableSet *failed = [NSMutableSet set];
            NSString *reason = [self receiveSkipping:skip into:received
                                              failed:failed];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_failed unionSet:failed];
                self->_busy = NO;
                if (received.count) [self announce:received];
                if (reason) [self explain:reason];
            });
        }
    });
}

// Returns why the last file that failed did so. Failed files stay where they
// are and are tried again after the next login.
- (NSString *)receiveSkipping:(NSSet *)skip into:(NSMutableArray *)received
                       failed:(NSMutableSet *)failed
{
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *inbox = @VM_AIRDROP_INBOX, *reason = nil;
    NSError *error = nil;
    NSArray *names = [files contentsOfDirectoryAtPath:inbox error:&error];
    if (!names) {
        if ([skip containsObject:inbox] || access(VM_AIRDROP_INBOX, F_OK) != 0)
            return nil;
        [failed addObject:inbox];
        return error.localizedDescription;
    }
    for (NSString *name in names) {
        if ([skip containsObject:name]) continue;
        NSString *directory = [inbox stringByAppendingPathComponent:name];
        BOOL complete = YES;
        for (NSString *item in [files contentsOfDirectoryAtPath:directory
                                                         error:NULL]) {
            NSString *path = [directory stringByAppendingPathComponent:item];
            NSString *target = Receive(path);
            if (!target) {
                reason = [NSString stringWithFormat:@"%@: %s", item,
                                                    strerror(errno)];
                [failed addObject:name];
                complete = NO;
                continue;
            }
            [received addObject:target];
            (void)unlink(path.fileSystemRepresentation);
        }
        if (complete) [files removeItemAtPath:directory error:NULL];
        // Never receive the same file again and again if it can't be removed.
        if (complete && [files fileExistsAtPath:directory])
            [failed addObject:name];
    }
    (void)rmdir(VM_AIRDROP_INBOX);  // stays if there is more in it
    return reason;
}

- (void)announce:(NSArray<NSString *> *)paths
{
    for (NSString *path in paths) {
        NSLog(@"Received a file with iPad AirDrop");
        // Bounces Downloads in the Dock.
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:
            @"com.apple.DownloadFileFinished" object:path];
    }
    // Without an app bundle (tests), macOS ends a process that asks for this.
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    UNUserNotificationCenter *center =
        UNUserNotificationCenter.currentNotificationCenter;
    center.delegate = self;
    // macOS asks the user the first time.
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert |
                                            UNAuthorizationOptionSound
        completionHandler:^(BOOL granted, NSError *error) {
        (void)error;
        if (!granted) return;
        UNMutableNotificationContent *content =
            [[[UNMutableNotificationContent alloc] init] autorelease];
        content.title = VML(@"Received with iPad AirDrop");
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *path in paths)
            [names addObject:path.lastPathComponent];
        content.body = [NSListFormatter
            localizedStringByJoiningStrings:names];
        content.sound = UNNotificationSound.defaultSound;
        content.userInfo = @{@"Paths": paths};
        [center addNotificationRequest:[UNNotificationRequest
            requestWithIdentifier:NSUUID.UUID.UUIDString content:content
                          trigger:nil] withCompletionHandler:nil];
    }];
}

- (void)explain:(NSString *)reason
{
    NSLog(@"Could not receive with iPad AirDrop: %@", reason);
#ifndef VM_AIRDROP_DOWNLOADS
    NSAlert *alert = [[[NSAlert alloc] init] autorelease];
    alert.messageText = VML(@"Couldn’t Receive File");
    alert.informativeText = reason;
    [alert addButtonWithTitle:VML(@"OK")];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
#endif
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:
             (void (^)(UNNotificationPresentationOptions))completionHandler
{
    (void)center; (void)notification;
    completionHandler(UNNotificationPresentationOptionBanner |
                      UNNotificationPresentationOptionSound);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler
{
    (void)center;
    NSMutableArray *urls = [NSMutableArray array];
    for (NSString *path in
            response.notification.request.content.userInfo[@"Paths"])
        [urls addObject:[NSURL fileURLWithPath:path]];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (urls.count)
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:urls];
        completionHandler();
    });
}

@end

void VMAirDropInboxStart(void)
{
    static VMAirDropInbox *inbox;
    if (!inbox) inbox = [[VMAirDropInbox alloc] init];
}
