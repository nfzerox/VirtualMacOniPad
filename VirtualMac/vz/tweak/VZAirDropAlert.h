#import <Foundation/Foundation.h>

// SpringBoard shows an AirDrop alert only after the alert's content extension
// answers configureWithCompletion:. For a failed transfer, iPadOS 14.7.1's
// extension logs "Unhandled state" and never answers, so the alert stays
// invisible, and every later AirDrop is added to it instead of being shown.
// This answers in the extension's place when it has not done so in time, which
// shows the "AirDrop Failed" alert as intended.
//
// enabled is asked each time an alert is prepared, so the setting applies to the
// next alert without a respring.
//
// Returns NO, changing nothing, if this iPadOS version has no such method.
BOOL VZInstallAirDropAlertFix(Class hostClass, NSTimeInterval timeout,
                              BOOL (*enabled)(void),
                              void (*log)(const char *message));
