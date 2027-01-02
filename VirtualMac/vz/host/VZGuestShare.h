#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// "Send with iPad AirDrop" in the macOS Share menu (vz/guest/share) opens the
// iPad share sheet for files from macOS. Everything goes through a folder in the
// VM's bundle that the app shares with it. VZGuestInbox.h is the other way.
//
//   <shared folder>/.VirtualMac-AirDrop/   made here while the VM runs; macOS
//                                          takes it as "this iPad can send"
//       <UUID>.tmp/                        macOS copies the files here, then
//       <UUID>/                            renames it, which is the request
//       <UUID>.reply                       "ok" or an error code, from here

// Starts watching the writable folders shared with the VM (paths). Replaces
// whatever was watched before. Any thread.
void VZGuestShareStart(NSArray<NSString *> *folders);
void VZGuestShareStop(void);

// Opens the iPad share sheet over the VM (VirtualMacApp.m). Main thread only.
// Returns an error code, or nil once the sheet is opening; completion then runs
// when it closes, and is not called after an error.
NSString * _Nullable VZPresentGuestShareSheet(NSArray<NSURL *> *items,
                                              void (^completion)(BOOL sent));

NS_ASSUME_NONNULL_END
