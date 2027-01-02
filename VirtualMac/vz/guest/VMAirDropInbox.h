#import <AppKit/AppKit.h>

// The macOS half of receiving files with the iPad's AirDrop. Moves files that
// Virtual Mac leaves in its transfer folder to Downloads. The layout is in
// vz/host/VZGuestInbox.h. Main thread; runs until the app quits.
void VMAirDropInboxStart(void);
