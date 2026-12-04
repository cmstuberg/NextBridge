/* NBDrive: the Nextcloud disk. Runs the engine's "drive serve" (a WebDAV server on 127.0.0.1 that
 * passes everything on to Nextcloud) and mounts it with the Mac's own WebDAV client as a volume
 * named "Nextcloud", with the one-time password the engine printed. Eject unmounts it and stops the
 * engine; at quit a busy disk is forced off (the engine also unmounts it if the app goes away).
 * Settings (NSUserDefaults): DriveAtLaunch (connect when NextBridge opens), DriveCacheMB.
 * 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

@class NBController, NBTask;

@interface NBDrive : NSObject {
  NBController *controller;            /* not retained */
  NBTask *task;
  NSString *path;                      /* where it's mounted, while it is */
  NSString *problem;                   /* the last thing that went wrong, or nil */
  int state;                           /* 0 off, 1 starting, 2 mounting, 3 on, 4 ejecting */
  short vol;
}
- (id)initWithController:(NBController *)c;
- (void)connect;
- (void)eject;
- (BOOL)forceOff;                      /* at quit: off, whatever holds it */
- (BOOL)connected;
- (BOOL)busy;                          /* starting, mounting or ejecting */
- (NSString *)path;
- (NSString *)problem;
@end
