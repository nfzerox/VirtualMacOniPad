#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Receives files for macOS: a file opened in Virtual Mac, for example after the
// iPad gets it with AirDrop, goes to Downloads in macOS. Guest Tools do the
// second half (vz/guest/VMAirDropInbox.h).
//
//   <support folder>/.AirDrop/<UUID>/<file>     on the iPad, waiting for a VM
//   <transfer folder>/.VirtualMac-Inbox/<UUID>/<file>
//                                               shared with the running VM.
//                                               macOS removes each folder when
//                                               it has the file, then the inbox
//
// Call everything here on the main thread.

// Hands over what is waiting, and later files as they come. transferFolder is
// shared with the VM and writable for it. Close it when the VM stops.
void VZGuestInboxOpen(NSString *supportFolder, NSString *transferFolder);
void VZGuestInboxClose(void);

// Takes one file. movable: it is this app's own copy. completion runs on the
// main thread; the file then is with the VM, or waiting for one.
void VZGuestInboxImport(NSString *supportFolder, NSURL *file, BOOL movable,
                        void (^completion)(NSError * _Nullable error));
BOOL VZGuestInboxIsWaiting(NSString *supportFolder);

NS_ASSUME_NONNULL_END
