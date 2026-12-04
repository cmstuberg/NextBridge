/* FakeGrowl.app: stands in for GrowlHelperApp in tests (bundle id
 * com.Growl.GrowlHelperApp, faceless). It does what the real one does for an app:
 *   - vends GrowlApplicationBridgePathway over Distributed Objects
 *   - takes registrations as .growlRegDict files (open-document event) or over DO
 *   - posts GROWL_IS_READY when it starts
 * Every registration and notification is appended to the property list at
 * $FAKE_GROWL_LOG (an array of {event, dict}). A note whose title starts with
 * "click" is "clicked" at once: the app gets <app>-<pid>-GrowlClicked! with the
 * note's click context, like a user click. Quits on the distributed notification
 * "PPCFakeGrowlQuit". */
#import <Cocoa/Cocoa.h>
#import "GrowlDefines.h"
#import "GrowlPathway.h"

static NSString *logPath;

static void logEvent (NSString *event, NSDictionary *d) {
    NSMutableArray *a = [NSMutableArray arrayWithContentsOfFile:logPath];
    if (a == nil) a = [NSMutableArray array];
    /* NSData icons stay in; NSImage (not a plist type) is replaced by a marker */
    NSMutableDictionary *clean = [NSMutableDictionary dictionary];
    NSEnumerator *e = [d keyEnumerator];
    id k;
    while ((k = [e nextObject])) {
        id v = [d objectForKey:k];
        if ([v isKindOfClass:[NSImage class]]) v = @"<NSImage>";
        [clean setObject:v forKey:k];
    }
    [a addObject:[NSDictionary dictionaryWithObjectsAndKeys:event, @"event", clean, @"dict", nil]];
    [a writeToFile:logPath atomically:YES];
}

@interface FakePathway : NSObject <GrowlNotificationProtocol>
@end
@implementation FakePathway
- (oneway void)registerApplicationWithDictionary:(bycopy NSDictionary *)dict { logEvent (@"register", dict); }
- (oneway void)postNotificationWithDictionary:(bycopy NSDictionary *)n {
    logEvent (@"post", n);
    NSString *title = [n objectForKey:GROWL_NOTIFICATION_TITLE];
    id ctx = [n objectForKey:GROWL_NOTIFICATION_CLICK_CONTEXT];
    if ([title hasPrefix:@"click"] && ctx != nil) {
        NSString *name = [NSString stringWithFormat:@"%@-%@-%@", [n objectForKey:GROWL_APP_NAME],
                          [n objectForKey:GROWL_APP_PID], GROWL_NOTIFICATION_CLICKED];
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName:name object:nil
            userInfo:[NSDictionary dictionaryWithObject:ctx forKey:GROWL_KEY_CLICKED_CONTEXT] deliverImmediately:YES];
    }
}
- (bycopy NSString *)growlVersion { return @"1.2.2-fake"; }
@end

@interface FakeGrowl : NSObject { NSConnection *conn; FakePathway *pathway; }
@end
@implementation FakeGrowl
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    pathway = [[FakePathway alloc] init];
    conn = [[NSConnection defaultConnection] retain];
    [conn setRootObject:pathway];
    if (![conn registerName:@"GrowlApplicationBridgePathway"]) {
        logEvent (@"error", [NSDictionary dictionaryWithObject:@"pathway name taken (is real Growl running?)" forKey:@"why"]);
    }
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self selector:@selector(quit:)
                                                            name:@"PPCFakeGrowlQuit" object:nil];
    logEvent (@"ready", [NSDictionary dictionary]);
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:GROWL_IS_READY object:nil
                                                                 userInfo:nil deliverImmediately:YES];
}
- (BOOL)application:(NSApplication *)app openFile:(NSString *)path {
    if (![[path pathExtension] isEqualToString:GROWL_REG_DICT_EXTENSION]) return NO;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
    logEvent (@"regdict", d != nil ? d : [NSDictionary dictionary]);
    [[NSFileManager defaultManager] removeFileAtPath:path handler:nil];
    return d != nil;
}
- (void)quit:(NSNotification *)n { [NSApp terminate:nil]; }
@end

int main (int argc, const char **argv) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    const char *lp = getenv ("FAKE_GROWL_LOG");
    if (lp == NULL) { fprintf (stderr, "FakeGrowl: set FAKE_GROWL_LOG\n"); return 2; }
    logPath = [[NSString stringWithUTF8String:lp] retain];
    [NSApplication sharedApplication];
    [NSApp setDelegate:[[FakeGrowl alloc] init]];
    [NSApp run];
    [pool release];
    return 0;
}
