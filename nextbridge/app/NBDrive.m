#import "NBDrive.h"
#import "NBController.h"
#import "NBTask.h"
#include <CoreServices/CoreServices.h>
#include <sys/param.h>
#include <sys/mount.h>

@implementation NBDrive

- (id)initWithController:(NBController *)c { if ((self = [super init])) controller = c; return self; }
- (void)dealloc { [task stop]; [task release]; [path release]; [problem release]; [super dealloc]; }
- (BOOL)connected { return state == 3; }
- (BOOL)busy { return state == 1 || state == 2 || state == 4; }
- (NSString *)path { return path; }
- (NSString *)problem { return problem; }

- (void)changed { [[NSNotificationCenter defaultCenter] postNotificationName:NBSyncChangedNotification object:nil]; }
- (void)fail:(NSString *)why {
  [problem release]; problem = [why retain];
  if (task) { [task stop]; [task autorelease]; task = nil; }
  state = 0; [path release]; path = nil;
  [self changed];
}

- (void)connect {
  NSString *mb; int n = [[NSUserDefaults standardUserDefaults] integerForKey:@"DriveCacheMB"];
  if (state || ![controller engine]) return;
  [problem release]; problem = nil;
  mb = [NSString stringWithFormat:@"%d", n > 0 ? n : 2048];
  state = 1;
  task = [[NBTask run:[controller engine] args:[NSArray arrayWithObjects:@"-p", @"drive", @"serve", @"0", mb, nil] input:nil
                target:self line:@selector(line:task:) done:@selector(taskDone:) tag:@"drive"] retain];
  [self changed];
}

/* "READY <port> <password>": mount it (off the main thread: the WebDAV client takes a moment) */
- (void)line:(NSString *)l task:(NBTask *)t {
  NSArray *w = [l componentsSeparatedByString:@" "];
  if (t != task || state != 1 || [w count] < 3 || ![[w objectAtIndex:0] isEqual:@"READY"]) return;
  state = 2;
  [NSThread detachNewThreadSelector:@selector(mountThread:) toTarget:self
                         withObject:[NSArray arrayWithObjects:[w objectAtIndex:1], [w objectAtIndex:2], nil]];
}
- (void)mountThread:(NSArray *)a {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
  NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%@/Nextcloud/", [a objectAtIndex:0]]];
  FSVolumeRefNum v = 0; OSStatus st; FSRef root; char p[MAXPATHLEN]; NSString *where = nil;
  st = FSMountServerVolumeSync((CFURLRef)u, NULL, CFSTR("nextbridge"), (CFStringRef)[a objectAtIndex:1], &v, 0);
  if (!st && !FSGetVolumeInfo(v, 0, NULL, kFSVolInfoNone, NULL, NULL, &root) && !FSRefMakePath(&root, (UInt8 *)p, sizeof p))
    where = [NSString stringWithUTF8String:p];
  [self performSelectorOnMainThread:@selector(mounted:) withObject:[NSArray arrayWithObjects:[NSNumber numberWithLong:st], [NSNumber numberWithShort:v], where ? where : @"", nil] waitUntilDone:NO];
  [pool release];
}
- (void)mounted:(NSArray *)r {
  long st = [[r objectAtIndex:0] longValue];
  if (state != 2) {                                        /* given up meanwhile: don't leave it mounted */
    if (!st && [[r objectAtIndex:2] length]) unmount([[r objectAtIndex:2] fileSystemRepresentation], MNT_FORCE);
    return;
  }
  if (st || ![[r objectAtIndex:2] length]) { [self fail:[NSString stringWithFormat:@"The Mac couldn't connect the Nextcloud disk (error %ld).", st]]; return; }
  vol = [[r objectAtIndex:1] shortValue];
  [path release]; path = [[r objectAtIndex:2] retain];
  state = 3;
  [self changed];
}

- (void)taskDone:(NBTask *)t {
  if (t != task) return;
  if (state == 4) { [task autorelease]; task = nil; state = 0; [path release]; path = nil; [self changed]; return; }
  [self fail:[[t errorText] length] ? [t errorText] : @"The Nextcloud disk stopped."];
}

/* ---- off ---- */
- (void)eject {
  if (state != 3) { if (state == 1 || state == 2) [self fail:nil]; return; }
  state = 4;
  [self changed];
  [NSThread detachNewThreadSelector:@selector(ejectThread:) toTarget:self withObject:[NSNumber numberWithShort:vol]];
}
- (void)ejectThread:(NSNumber *)v {
  NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init]; pid_t who = 0;
  OSStatus st = FSUnmountVolumeSync([v shortValue], 0, &who);
  [self performSelectorOnMainThread:@selector(ejected:) withObject:[NSNumber numberWithLong:st] waitUntilDone:NO];
  [pool release];
}
- (void)ejected:(NSNumber *)st {
  if (state != 4) return;
  if ([st longValue]) {                                    /* something has files open on it */
    state = 3; [self changed];
    NSRunAlertPanel(@"The Nextcloud disk is in use.", @"Quit the app that's using files on it (Lightroom, for example), then eject it again.", @"OK", nil, nil);
    return;
  }
  [task stop];                                             /* taskDone: finishes it */
}
- (BOOL)forceOff {
  pid_t who = 0;
  if (state == 3 && FSUnmountVolumeSync(vol, 0, &who) && path) unmount([path fileSystemRepresentation], MNT_FORCE);
  if (task) { state = 4; [task stop]; [task autorelease]; task = nil; }
  state = 0;
  return YES;
}
@end
