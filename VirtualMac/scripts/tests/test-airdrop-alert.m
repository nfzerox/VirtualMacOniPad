#import "../../vz/tweak/VZAirDropAlert.h"

#include <stdio.h>

typedef void (^Completion)(void);

@interface FakeAlert : NSObject
@property (copy) NSString *extensionIdentifier;
@end
@implementation FakeAlert
@end

@interface FakeHost : NSObject
@property (strong) FakeAlert *userNotification;
@property (copy) Completion pending;
@property BOOL answersNow;
- (void)configureWithCompletion:(Completion)completion;
@end
@implementation FakeHost
- (void)configureWithCompletion:(Completion)completion
{
    self.pending = completion;
    if (self.answersNow)
        completion();
}
@end

@interface WrongHost : NSObject
- (void)configureWithCompletion:(int)value;
@end
@implementation WrongHost
- (void)configureWithCompletion:(int)value { (void)value; }
@end

static int gChecks, gFailures, gLogs;
static BOOL gOn = YES;
static BOOL Enabled(void) { return gOn; }
static void CountLog(const char *message) { (void)message; gLogs++; }
static void Check(BOOL passed, const char *name)
{
    gChecks++;
    if (!passed) {
        gFailures++;
        fprintf(stderr, "FAIL: %s\n", name);
    }
}
static void Run(NSTimeInterval seconds)
{
    [NSRunLoop.mainRunLoop runUntilDate:
        [NSDate dateWithTimeIntervalSinceNow:seconds]];
}
static FakeHost *Host(NSString *identifier, BOOL answersNow)
{
    FakeHost *host = [[FakeHost new] autorelease];
    host.userNotification = [[FakeAlert new] autorelease];
    host.userNotification.extensionIdentifier = identifier;
    host.answersNow = answersNow;
    return host;
}

int main(void)
{
    NSString *airDrop = @"com.apple.Sharing.AirDropAlertUI";
    __block int count = 0;
    @autoreleasepool {
        Check(!VZInstallAirDropAlertFix(Nil, 0.2, Enabled, CountLog), "missing class");
        Check(!VZInstallAirDropAlertFix(WrongHost.class, 0.2, Enabled, CountLog),
              "different signature is left alone");
        Check(VZInstallAirDropAlertFix(FakeHost.class, 0.2, Enabled, CountLog), "install");
        Check(!VZInstallAirDropAlertFix(FakeHost.class, 0.2, Enabled, CountLog),
              "second install is refused");

        [Host(airDrop, YES) configureWithCompletion:^{ count++; }];
        Check(count == 1, "a normal answer passes straight through");
        Run(0.4);
        Check(count == 1 && gLogs == 0, "the timeout stays quiet afterwards");

        count = 0;
        FakeHost *stuck = Host(airDrop, NO);
        [stuck configureWithCompletion:^{
            Check(NSThread.isMainThread, "answered on the main thread");
            count++;
        }];
        Run(0.1);
        Check(count == 0, "does not answer early");
        Run(0.3);
        Check(count == 1 && gLogs == 1, "a stuck alert is answered");
        stuck.pending();
        Check(count == 1, "a late answer is ignored");

        count = 0;
        FakeHost *slow = Host(airDrop, NO);
        [slow configureWithCompletion:^{ count++; }];
        Run(0.1);
        slow.pending();
        Run(0.4);
        Check(count == 1 && gLogs == 1, "a slow answer counts once");

        count = 0;
        FakeHost *other = Host(@"com.example.other", NO);
        [other configureWithCompletion:^{ count++; }];
        [Host(nil, NO) configureWithCompletion:^{ count++; }];
        Run(0.4);
        Check(count == 0, "other alerts are never answered");
        other.pending();
        Check(count == 1, "other alerts still work");

        count = 0;
        gOn = NO;
        FakeHost *off = Host(airDrop, NO);
        [off configureWithCompletion:^{ count++; }];
        Run(0.4);
        Check(count == 0, "switched off, iPadOS behaves as usual");
        off.pending();
        Check(count == 1, "switched off, normal answers still work");
        gOn = YES;
        [Host(airDrop, NO) configureWithCompletion:^{ count++; }];
        Run(0.4);
        Check(count == 2, "switching back on applies to the next alert");

        [Host(airDrop, NO) configureWithCompletion:nil];
        count = 0;
        @autoreleasepool {
            [Host(airDrop, NO) configureWithCompletion:^{ count++; }];
        }
        Run(0.4);
        Check(count == 1, "answered after the host is released");

        count = 0;
        for (int index = 0; index < 200; index++) {
            FakeHost *race = Host(airDrop, NO);
            [race configureWithCompletion:^{
                @synchronized(airDrop) { count++; }
            }];
            Completion pending = [[race.pending copy] autorelease];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5),
                           dispatch_get_global_queue(0, 0), ^{ pending(); });
        }
        Run(0.8);
        Check(count == 200, "racing answers count once each");
    }
    printf("AirDrop alert: %d checks, %d failures\n", gChecks, gFailures);
    return gFailures != 0;
}
