/* fwtest: GrowlTest.app embeds build/Growl.framework the way a real app does and,
 * in a logged-in GUI session, checks against FakeGrowl.app (test/fakegrowl.m):
 *   - with no Growl running: not running, notifying is a harmless no-op
 *   - FakeGrowl starts -> the bridge sees GROWL_IS_READY and registers the app
 *   - notes arrive with title, description, name, priority, sticky, icon, identifier
 *   - a click comes back to the delegate with the note's click context
 *
 *   GrowlTest <FakeGrowl.app> <scratch dir>
 * Prints "fwtest: PASS/FAIL: ..." per check; exits 0 only if all pass. */
#import <Cocoa/Cocoa.h>
#import <Growl/Growl.h>

static int failures = 0;
static void expect (BOOL ok, NSString *what) {
    printf ("fwtest: %s: %s\n", ok ? "PASS" : "FAIL", [what UTF8String]);
    fflush (stdout);
    if (!ok) failures++;
}

@interface Tester : NSObject <GrowlApplicationBridgeDelegate> {
@public
    NSString *fake, *dir, *logPath;
    NSTask *task;
    BOOL ready;
    id clicked;
}
@end

@implementation Tester
- (NSDictionary *)registrationDictionaryForGrowl {
    NSArray *all = [NSArray arrayWithObjects:@"Normal", @"Urgent", nil];
    return [NSDictionary dictionaryWithObjectsAndKeys:all, GROWL_NOTIFICATIONS_ALL, all, GROWL_NOTIFICATIONS_DEFAULT, nil];
}
- (NSString *)applicationNameForGrowl { return @"GrowlTest"; }
- (void)growlIsReady { ready = YES; }
- (void)growlNotificationWasClicked:(id)context { [clicked release]; clicked = [context retain]; }

- (void)spin:(double)secs { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:secs]]; }

- (NSArray *)events:(NSString *)kind {
    NSMutableArray *out = [NSMutableArray array];
    NSEnumerator *e = [[NSArray arrayWithContentsOfFile:logPath] objectEnumerator];
    NSDictionary *d;
    while ((d = [e nextObject])) if ([[d objectForKey:@"event"] isEqualToString:kind]) [out addObject:[d objectForKey:@"dict"]];
    return out;
}
- (BOOL)waitEvents:(NSString *)kind count:(unsigned)n timeout:(double)t {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:t];
    while ([[self events:kind] count] < n && [end timeIntervalSinceNow] > 0) [self spin:0.1];
    return [[self events:kind] count] >= n;
}

- (void)run {
    logPath = [[dir stringByAppendingPathComponent:@"fakegrowl.plist"] retain];
    [[NSFileManager defaultManager] removeFileAtPath:logPath handler:nil];
    NSBundle *fw = [NSBundle bundleForClass:[GrowlApplicationBridge class]];
    expect ([[fw bundlePath] hasPrefix:[[NSBundle mainBundle] bundlePath]],
            [NSString stringWithFormat:@"framework loads from inside the app (%@, %@)",
             [[fw bundlePath] lastPathComponent], [fw objectForInfoDictionaryKey:@"CFBundleShortVersionString"]]);

    /* 1. no Growl */
    expect (![GrowlApplicationBridge isGrowlRunning], @"no Growl running yet");
    /* without this, a Growl started after the app never hears of it (and drops its notes) */
    [GrowlApplicationBridge setWillRegisterWhenGrowlIsReady:YES];
    [GrowlApplicationBridge setGrowlDelegate:self];
    [GrowlApplicationBridge notifyWithTitle:@"nobody" description:@"no Growl" notificationName:@"Normal"
                                   iconData:nil priority:0 isSticky:NO clickContext:nil];
    [self spin:0.5];
    expect ([[self events:@"post"] count] == 0, @"notify without Growl is a no-op");

    /* 2. Growl starts */
    task = [[NSTask alloc] init];
    [task setLaunchPath:[[NSBundle bundleWithPath:fake] executablePath]];
    NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    [env setObject:logPath forKey:@"FAKE_GROWL_LOG"];
    [task setEnvironment:env];
    [task launch];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:15];
    while (!ready && [end timeIntervalSinceNow] > 0) [self spin:0.1];
    expect (ready, @"delegate told growlIsReady when Growl starts");
    expect ([GrowlApplicationBridge isGrowlRunning], @"isGrowlRunning");
    expect ([[self events:@"error"] count] == 0, @"fake got the pathway name (no real Growl in the way)");
    BOOL reg = [self waitEvents:@"regdict" count:1 timeout:10] || [self waitEvents:@"register" count:1 timeout:1];
    NSDictionary *r = [[self events:@"regdict"] count] ? [[self events:@"regdict"] lastObject] : [[self events:@"register"] lastObject];
    expect (reg && [[r objectForKey:GROWL_APP_NAME] isEqualToString:@"GrowlTest"] &&
            [[r objectForKey:GROWL_NOTIFICATIONS_ALL] count] == 2,
            [NSString stringWithFormat:@"app registered with its notification names (%@)",
             [[self events:@"regdict"] count] ? @"open-document event" : @"Distributed Objects"]);

    /* 2b. registering while Growl runs (an app started after Growl): open-document event */
    unsigned nreg = [[self events:@"regdict"] count];
    [GrowlApplicationBridge reregisterGrowlNotifications];
    expect ([self waitEvents:@"regdict" count:nreg + 1 timeout:10] &&
            [[[[self events:@"regdict"] lastObject] objectForKey:GROWL_APP_NAME] isEqualToString:@"GrowlTest"],
            @"registering with Growl already running (open-document event)");

    /* 3. a note */
    [GrowlApplicationBridge notifyWithTitle:@"hello" description:[NSString stringWithUTF8String:"from the test \xe2\x9c\x93"] notificationName:@"Normal"
                                   iconData:nil priority:1 isSticky:NO clickContext:nil identifier:@"n1"];
    expect ([self waitEvents:@"post" count:1 timeout:5], @"note delivered");
    NSDictionary *p = [[self events:@"post"] lastObject];
    expect ([[p objectForKey:GROWL_NOTIFICATION_TITLE] isEqualToString:@"hello"] &&
            [[p objectForKey:GROWL_NOTIFICATION_NAME] isEqualToString:@"Normal"] &&
            [[p objectForKey:GROWL_APP_NAME] isEqualToString:@"GrowlTest"] &&
            [[p objectForKey:GROWL_NOTIFICATION_PRIORITY] intValue] == 1 &&
            ![[p objectForKey:GROWL_NOTIFICATION_STICKY] boolValue] &&
            [[p objectForKey:GROWL_NOTIFICATION_IDENTIFIER] isEqualToString:@"n1"],
            @"title, name, app, priority, identifier arrive");
    expect ([[p objectForKey:GROWL_NOTIFICATION_DESCRIPTION] isEqualToString:
             [NSString stringWithUTF8String:"from the test \xe2\x9c\x93"]], @"UTF-8 description intact");
    expect ([[p objectForKey:GROWL_APP_ICON] isKindOfClass:[NSData class]] && [[p objectForKey:GROWL_APP_ICON] length] > 1000,
            @"the app's icon is sent");

    /* 4. sticky + priority 2 */
    [GrowlApplicationBridge notifyWithTitle:@"urgent" description:@"sticky" notificationName:@"Urgent"
                                   iconData:nil priority:2 isSticky:YES clickContext:nil];
    [self waitEvents:@"post" count:2 timeout:5];
    p = [[self events:@"post"] lastObject];
    expect ([[p objectForKey:GROWL_NOTIFICATION_STICKY] boolValue] && [[p objectForKey:GROWL_NOTIFICATION_PRIORITY] intValue] == 2,
            @"sticky note with priority 2");

    /* 5. click */
    [GrowlApplicationBridge notifyWithTitle:@"click me" description:@"" notificationName:@"Normal"
                                   iconData:nil priority:0 isSticky:NO clickContext:@"ctx-42"];
    end = [NSDate dateWithTimeIntervalSinceNow:8];
    while (clicked == nil && [end timeIntervalSinceNow] > 0) [self spin:0.1];
    expect ([clicked isEqual:@"ctx-42"], [NSString stringWithFormat:@"click comes back with its context (%@)", clicked]);

    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"PPCFakeGrowlQuit" object:nil
                                                                 userInfo:nil deliverImmediately:YES];
    end = [NSDate dateWithTimeIntervalSinceNow:5];
    while ([task isRunning] && [end timeIntervalSinceNow] > 0) [self spin:0.1];
    if ([task isRunning]) [task terminate];

    printf ("fwtest: %s (%s)\n", failures ? "FAILED" : "all passed", PPC_SLICE);
    exit (failures ? 1 : 0);
}
- (void)applicationDidFinishLaunching:(NSNotification *)n { [self performSelector:@selector(run) withObject:nil afterDelay:0]; }
@end

int main (int argc, const char **argv) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (argc != 3) { fprintf (stderr, "usage: GrowlTest FakeGrowl.app scratchdir\n"); return 2; }
    Tester *t = [[Tester alloc] init];
    t->fake = [[NSString stringWithUTF8String:argv[1]] retain];
    t->dir = [[NSString stringWithUTF8String:argv[2]] retain];
    [NSApplication sharedApplication];
    [NSApp setDelegate:t];
    [NSApp run];
    [pool release];
    return 0;
}
