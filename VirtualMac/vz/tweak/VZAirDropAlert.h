#import <Foundation/Foundation.h>

// SpringBoard shows an AirDrop alert only after the alert's content extension
// answers configureWithCompletion:. For a failed transfer, iPadOS 14.7.1's
// extension logs "Unhandled state" and never answers, so the alert stays
// invisible, and every later AirDrop is added to it instead of being shown.
// This answers in the extension's place when it has not done so in time, which
// shows the "AirDrop Failed" alert as intended.
//
// Returns NO, changing nothing, if this iPadOS version has no such method.
BOOL VZInstallAirDropAlertFix(Class hostClass, NSTimeInterval timeout,
                              void (*log)(const char *message));
