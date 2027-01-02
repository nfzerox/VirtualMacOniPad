#import "VZAirDropAlert.h"

#import <objc/message.h>
#import <objc/runtime.h>

#include <stdatomic.h>
#include <string.h>

typedef void (^VZConfigureCompletion)(void);

static IMP gOriginalConfigure;
static NSTimeInterval gTimeout;
static BOOL (*gEnabled)(void);
static void (*gLog)(const char *message);

static BOOL VZHostsAirDropAlert(id host)
{
    SEL alertSelector = sel_registerName("userNotification");
    if (![host respondsToSelector:alertSelector])
        return NO;
    id alert = ((id (*)(id, SEL))objc_msgSend)(host, alertSelector);
    SEL identifierSelector = sel_registerName("extensionIdentifier");
    if (![alert respondsToSelector:identifierSelector])
        return NO;
    id identifier = ((id (*)(id, SEL))objc_msgSend)(alert, identifierSelector);
    return [identifier isKindOfClass:NSString.class] &&
        [identifier isEqualToString:@"com.apple.Sharing.AirDropAlertUI"];
}

static void VZConfigure(id self, SEL selector, VZConfigureCompletion completion)
{
    void (*original)(id, SEL, VZConfigureCompletion) =
        (void (*)(id, SEL, VZConfigureCompletion))gOriginalConfigure;
    if (!completion || !VZHostsAirDropAlert(self) || !gEnabled()) {
        original(self, selector, completion);
        return;
    }

    // Whichever comes first, the extension or the timeout, answers. A late
    // answer must not present the same alert a second time.
    __block atomic_flag answered = ATOMIC_FLAG_INIT;
    VZConfigureCompletion answer = [[completion copy] autorelease];
    original(self, selector, ^{
        if (!atomic_flag_test_and_set(&answered))
            answer();
    });
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gTimeout * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            if (atomic_flag_test_and_set(&answered))
                return;
            if (gLog)
                gLog("showed an AirDrop alert whose content never answered");
            answer();
        });
}

BOOL VZInstallAirDropAlertFix(Class hostClass, NSTimeInterval timeout,
                              BOOL (*enabled)(void),
                              void (*log)(const char *message))
{
    if (!hostClass || !enabled || gOriginalConfigure)
        return NO;
    Method method = class_getInstanceMethod(
        hostClass, sel_registerName("configureWithCompletion:"));
    const char *types = method ? method_getTypeEncoding(method) : NULL;
    if (!types || strcmp(types, "v24@0:8@?16") != 0)
        return NO;
    gTimeout = timeout;
    gEnabled = enabled;
    gLog = log;
    gOriginalConfigure = method_getImplementation(method);
    // Adds an override when the method is inherited, so that a superclass
    // shared with other alerts is never changed.
    if (!class_addMethod(hostClass, method_getName(method),
                         (IMP)VZConfigure, types))
        method_setImplementation(method, (IMP)VZConfigure);
    return YES;
}
