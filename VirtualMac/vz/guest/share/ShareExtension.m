// "Send with iPad AirDrop" in the macOS Share menu.
//
// Copies the shared files to a folder shared with the iPad, where Virtual Mac
// picks them up and opens the iPad's share sheet. The layout is described in
// vz/host/VZGuestShare.h.
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <copyfile.h>
#import <os/log.h>
#include <sys/stat.h>

#ifndef VM_SHARED_FILES  // tests
#define VM_SHARED_FILES "/Volumes/My Shared Files"
#endif

static const NSTimeInterval kReplyTimeout = 10;
static NSString * const kFailure = @"Something went wrong.";

static NSString *Explain(NSString *code)
{
    if (!code)
        return @"The iPad didn’t answer. Wait a moment, then try again.";
    if ([code isEqualToString:@"busy"])
        return @"Close the panel that is open in Virtual Mac on the iPad, then "
                "try again.";
    if ([code isEqualToString:@"inactive"])
        return @"Bring Virtual Mac to the front on the iPad, then try again.";
    if ([code isEqualToString:@"graphics_unavailable"])
        return @"The iPad can’t show its sharing panel right now.";
    if ([code isEqualToString:@"too_many_items"])
        return @"You can send up to 100 items at a time.";
    return kFailure;
}

// The iPad puts this folder in every shared folder that macOS may write to.
static NSString *StagingDirectory(void)
{
    NSFileManager *files = NSFileManager.defaultManager;
    NSArray *names = [[files contentsOfDirectoryAtPath:@VM_SHARED_FILES error:NULL]
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *name in names) {
        NSString *path = [[@VM_SHARED_FILES stringByAppendingPathComponent:name]
            stringByAppendingPathComponent:@".VirtualMac-AirDrop"];
        BOOL directory = NO;
        if ([files fileExistsAtPath:path isDirectory:&directory] && directory &&
            access(path.fileSystemRepresentation, W_OK) == 0)
            return path;
    }
    return nil;
}

// A name not used yet in this batch: "a.txt", "a 2.txt", ...
static NSString *UniqueName(NSString *name, NSMutableSet *used)
{
    NSString *candidate = name;
    // Compare without case: the iPad's volume may not tell them apart.
    for (int n = 2; [used containsObject:candidate.lowercaseString]; n++) {
        candidate = [NSString stringWithFormat:@"%@ %d",
            name.stringByDeletingPathExtension, n];
        if (name.pathExtension.length)
            candidate = [candidate stringByAppendingPathExtension:name.pathExtension];
    }
    [used addObject:candidate.lowercaseString];
    return candidate;
}

// Returns nil, or a sentence for the user. AirDrop takes files, so a folder or
// an app is sent as a zip, which a read "for uploading" makes.
static NSString *Copy(NSString *path, NSString *directory, NSMutableSet *used)
{
    NSURL *source = [NSURL fileURLWithPath:path].URLByResolvingSymlinksInPath;
    BOOL folder = NO;
    [NSFileManager.defaultManager fileExistsAtPath:source.path isDirectory:&folder];
    NSString *name = path.lastPathComponent;
    if (folder)
        name = [name stringByAppendingPathExtension:@"zip"];
    const char *target = [directory stringByAppendingPathComponent:
        UniqueName(name, used)].fileSystemRepresentation;
    __block int failure = EIO;
    void (^copy)(NSURL *) = ^(NSURL *url) {
        // Contents only. Flags, ACLs and quarantine stay in macOS.
        failure = copyfile(url.fileSystemRepresentation, target, NULL,
                           COPYFILE_DATA | COPYFILE_EXCL) ? errno : 0;
        (void)chmod(target, 0644);
    };
    NSError *error = nil;
    if (folder)
        [[NSFileCoordinator new] coordinateReadingItemAtURL:source
            options:NSFileCoordinatorReadingForUploading error:&error
            byAccessor:copy];
    else
        copy(source);
    if (!failure)
        return nil;
    return [NSString stringWithFormat:@"Couldn’t copy “%@”: %@",
        path.lastPathComponent,
        error.localizedDescription ?: @(strerror(failure))];
}

@interface VMShareViewController : NSViewController
@end

@implementation VMShareViewController {
    NSTextField *_label;
    NSProgressIndicator *_spinner;
    NSButton *_button;
    NSMutableArray<NSURL *> *_temporary;
    BOOL _started, _finished;
    _Atomic BOOL _cancelled;
}

- (void)loadView
{
    _spinner = [NSProgressIndicator new];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeSmall;
    _spinner.displayedWhenStopped = NO;
    [_spinner startAnimation:nil];
    _label = [NSTextField wrappingLabelWithString:@"Opening AirDrop on the iPad…"];
    _label.selectable = NO;
    _button = [NSButton buttonWithTitle:@"Cancel" target:self
                                 action:@selector(close:)];
    _button.keyEquivalent = @"\e";

    NSStackView *row = [NSStackView stackViewWithViews:@[_spinner, _label]];
    NSStackView *stack = [NSStackView stackViewWithViews:@[row, _button]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeTrailing;
    stack.spacing = 16;
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    [row.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor
                                      constant:20].active = YES;
    [stack.widthAnchor constraintEqualToConstant:340].active = YES;
    self.view = stack;
}

- (void)viewDidAppear
{
    [super viewDidAppear];
    if (_started)
        return;
    _started = YES;
    [self gather];
}

- (void)close:(id)sender
{
    (void)sender;
    if (_finished)
        return;
    _finished = YES;
    _cancelled = YES;
    [self.extensionContext cancelRequestWithError:
        [NSError errorWithDomain:NSCocoaErrorDomain
                            code:NSUserCancelledError userInfo:nil]];
}

- (void)fail:(NSString *)message
{
    if (_finished)
        return;
    os_log_error(OS_LOG_DEFAULT, "iPad AirDrop: %{public}@",
                 message ?: kFailure);
    [_spinner stopAnimation:nil];
    _spinner.hidden = YES;
    _label.stringValue = [@"Couldn’t send with iPad AirDrop. "
        stringByAppendingString:message.length ? message : kFailure];
    _button.title = @"OK";
    _button.keyEquivalent = @"\r";
}

- (NSURL *)temporaryFile:(NSString *)name error:(NSError **)error
{
    NSURL *directory = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory
            withIntermediateDirectories:YES attributes:nil error:error])
        return nil;
    @synchronized (_temporary) { [_temporary addObject:directory]; }
    return [directory URLByAppendingPathComponent:name];
}

// A file on disk is used in place. An app that shares only the contents, such
// as a picture, gets a temporary file.
- (void)gather
{
    NSMutableArray<NSItemProvider *> *providers = [NSMutableArray array];
    for (NSExtensionItem *item in self.extensionContext.inputItems)
        [providers addObjectsFromArray:item.attachments ?: @[]];
    NSMutableArray *paths = [NSMutableArray array];
    _temporary = [NSMutableArray array];
    for (NSUInteger i = 0; i < providers.count; i++)
        [paths addObject:NSNull.null];
    __block NSError *failure = nil;
    dispatch_group_t group = dispatch_group_create();
    void (^store)(NSUInteger, NSURL *, NSError *) =
        ^(NSUInteger index, NSURL *url, NSError *error) {
        @synchronized (paths) {
            if (url.isFileURL)
                paths[index] = url.path;
            else if (!failure)
                failure = error;
        }
        dispatch_group_leave(group);
    };
    [providers enumerateObjectsUsingBlock:^(NSItemProvider *provider,
                                            NSUInteger index, BOOL *stop) {
        (void)stop;
        dispatch_group_enter(group);
        if ([provider hasItemConformingToTypeIdentifier:UTTypeFileURL.identifier]) {
            [provider loadItemForTypeIdentifier:UTTypeFileURL.identifier options:nil
                completionHandler:^(id<NSSecureCoding> item, NSError *error) {
                id value = item;
                NSURL *url = [value isKindOfClass:NSURL.class] ? value
                    : [value isKindOfClass:NSData.class]
                        ? [NSURL URLWithDataRepresentation:value relativeToURL:nil]
                        : nil;
                store(index, url, error);
            }];
            return;
        }
        // A type with a file extension names a real file format.
        NSString *type = nil;
        for (NSString *candidate in provider.registeredTypeIdentifiers) {
            UTType *format = [UTType typeWithIdentifier:candidate];
            if ([format conformsToType:UTTypeData] &&
                format.preferredFilenameExtension) {
                type = candidate;
                break;
            }
        }
        if (type) {
            [provider loadFileRepresentationForTypeIdentifier:type
                completionHandler:^(NSURL *url, NSError *error) {
                // The file goes away when this block returns.
                NSString *name = url.lastPathComponent;
                if (!name.pathExtension.length)
                    name = [name stringByAppendingPathExtension:[UTType
                        typeWithIdentifier:type].preferredFilenameExtension];
                NSURL *copy = url ? [self temporaryFile:name error:&error] : nil;
                if (copy && ![NSFileManager.defaultManager copyItemAtURL:url
                                                       toURL:copy error:&error])
                    copy = nil;
                store(index, copy, error);
            }];
            return;
        }
        if (![provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
            store(index, nil, nil);
            return;
        }
        // An app that shares an NSImage sends the object, not a picture file.
        [provider loadItemForTypeIdentifier:UTTypeImage.identifier options:nil
            completionHandler:^(NSImage *image, NSError *error) {
            NSData *tiff = image.TIFFRepresentation;
            NSData *png = tiff ? [[NSBitmapImageRep imageRepWithData:tiff]
                representationUsingType:NSBitmapImageFileTypePNG
                             properties:@{}] : nil;
            NSURL *copy = png ? [self temporaryFile:@"Image.png" error:&error] : nil;
            if (copy && ![png writeToURL:copy options:0 error:&error])
                copy = nil;
            store(index, copy, error);
        }];
    }];
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        // Never send part of a selection without saying so.
        if (!paths.count || [paths containsObject:NSNull.null]) {
            [self fail:failure.localizedDescription ?: @"Only files can be sent."];
            return;
        }
        [self send:paths];
    });
}

- (void)send:(NSArray<NSString *> *)paths
{
    if (_finished)
        return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *failure = [self deliver:paths];
        for (NSURL *directory in self->_temporary)
            [NSFileManager.defaultManager removeItemAtURL:directory error:NULL];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_finished)
                return;
            if (failure) {
                [self fail:failure];
                return;
            }
            self->_finished = YES;
            [self.extensionContext completeRequestReturningItems:@[]
                                               completionHandler:nil];
        });
    });
}

// Returns nil once the iPad's share sheet is open, or a sentence for the user.
- (NSString *)deliver:(NSArray<NSString *> *)paths
{
    if (paths.count > 100)
        return Explain(@"too_many_items");
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *staging = StagingDirectory();
    if (!staging)
        return @"This Mac has no shared folder it can write to. In Virtual Mac "
                "on the iPad, add a shared folder to this Mac’s settings with "
                "Read Only off, then start it again.";
    NSString *request = [staging
        stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *partial = [request stringByAppendingPathExtension:@"tmp"];
    NSString *reply = [request stringByAppendingPathExtension:@"reply"];
    NSError *error = nil;
    if (![files createDirectoryAtPath:partial withIntermediateDirectories:NO
                           attributes:nil error:&error])
        return error.localizedDescription;
    NSMutableSet *used = [NSMutableSet set];
    for (NSString *path in paths) {
        NSString *failure = _cancelled ? kFailure : Copy(path, partial, used);
        if (failure) {
            [files removeItemAtPath:partial error:NULL];
            return failure;
        }
    }
    if (_cancelled || ![files moveItemAtPath:partial toPath:request error:&error]) {
        [files removeItemAtPath:partial error:NULL];
        return error.localizedDescription ?: kFailure;
    }
    NSString *answer = nil;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kReplyTimeout];
    while (!answer && !_cancelled && deadline.timeIntervalSinceNow > 0) {
        usleep(100 * 1000);
        answer = [NSString stringWithContentsOfFile:reply
            encoding:NSUTF8StringEncoding error:NULL];
    }
    [files removeItemAtPath:reply error:NULL];
    if ([answer isEqualToString:@"ok"])
        return nil;  // the iPad removes the files
    [files removeItemAtPath:request error:NULL];
    return Explain(answer);
}

@end
