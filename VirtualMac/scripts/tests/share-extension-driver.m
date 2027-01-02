// Shares files through macOS's own sharing service, as Finder does.
// usage: driver <title> <result> [--image] <file>...
#import <Cocoa/Cocoa.h>
@interface Driver : NSObject <NSSharingServiceDelegate>
@property (copy) NSString *result;
@end
@implementation Driver
- (void)finish:(NSString *)text {
    [text writeToFile:self.result atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    exit(0);
}
- (void)sharingService:(NSSharingService *)s didShareItems:(NSArray *)i { (void)s; (void)i; [self finish:@"shared"]; }
- (void)sharingService:(NSSharingService *)s didFailToShareItems:(NSArray *)i error:(NSError *)e {
    (void)s; (void)i; [self finish:[@"failed " stringByAppendingString:e.description]]; }
@end
int main(int argc, char **argv) { @autoreleasepool {
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    Driver *driver = [Driver new]; driver.result = @(argv[2]);
    NSMutableArray *items = [NSMutableArray array];
    BOOL image = argc > 3 && !strcmp(argv[3], "--image");
    for (int i = image ? 4 : 3; i < argc; i++)
        [items addObject:image ? (id)[[NSImage alloc] initWithContentsOfFile:@(argv[i])]
                               : (id)[NSURL fileURLWithPath:@(argv[i])]];
    dispatch_async(dispatch_get_main_queue(), ^{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray *services = [NSSharingService sharingServicesForItems:items];
#pragma clang diagnostic pop
        for (NSSharingService *service in services) {
            printf("service %s\n", service.title.UTF8String);
            if (![service.title isEqualToString:@(argv[1])]) continue;
            fflush(stdout);
            service.delegate = driver;
            [service performWithItems:items];
            return;
        }
        [driver finish:@"not offered"];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [driver finish:@"timeout"]; });
    [NSApp run];
} }
