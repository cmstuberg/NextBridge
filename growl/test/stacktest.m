/* stacktest: do Growl's bubbles move up when one above them goes away?
 *
 * Runs against a real Growl 1.2.x (installed for this user; the Makefile does that)
 * in a logged-in GUI session. Posts three notes with the Smoke style: A, then B 2.5 s
 * later (neither sticky, so each leaves by itself after a few seconds), and C (sticky).
 * Reads where GrowlHelperApp's windows are from the window server, then:
 *   1. A, B, C stack down from the top-right corner
 *   2. A leaves -> B moves to where A was, C to where B was
 *   3. B leaves -> C moves to the top
 * (A click closes a bubble through the same path; synthetic clicks don't reach Growl's
 * windows in the test session, so the bubbles leave by timing out.)
 * Mac OS X 10.5 (CGWindowList). With the official Growl 1.2.2, steps 2 and 3 fail:
 * that's the bug this checks for.
 *
 *   StackTest [expect-stay]   (expect-stay: pass only if the bubbles do NOT move,
 *                              i.e. confirm the official Growl's behaviour)
 * Prints "stacktest: PASS/FAIL: ..." per check; exits 0 only if all pass. */
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Growl/Growl.h>

static int failures = 0;
static void expect (BOOL ok, NSString *what) {
    printf ("stacktest: %s: %s\n", ok ? "PASS" : "FAIL", [what UTF8String]);
    fflush (stdout);
    if (!ok) failures++;
}

static void spin (double secs) { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:secs]]; }

/* GrowlHelperApp's on-screen windows, top first (window-server coordinates: y down) */
static NSArray *bubbles (void) {
    NSMutableArray *out = [NSMutableArray array];
    CFArrayRef list = CGWindowListCopyWindowInfo (kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    NSEnumerator *e = [(NSArray *) list objectEnumerator];
    NSDictionary *w;
    while ((w = [e nextObject])) {
        if (![[w objectForKey:(id) kCGWindowOwnerName] isEqualToString:@"GrowlHelperApp"]) continue;
        CGRect r;
        if (!CGRectMakeWithDictionaryRepresentation ((CFDictionaryRef) [w objectForKey:(id) kCGWindowBounds], &r)) continue;
        if (r.size.width < 50 || r.size.height < 20) continue;
        [out addObject:[NSValue valueWithRect:NSMakeRect (r.origin.x, r.origin.y, r.size.width, r.size.height)]];
    }
    CFRelease (list);
    [out sortUsingSelector:@selector(compareTop:)];
    return out;
}

@interface NSValue (Top)
- (NSComparisonResult)compareTop:(NSValue *)o;
@end
@implementation NSValue (Top)
- (NSComparisonResult)compareTop:(NSValue *)o {
    float a = [self rectValue].origin.y, b = [o rectValue].origin.y;
    return a < b ? NSOrderedAscending : a > b ? NSOrderedDescending : NSOrderedSame;
}
@end

static float top (NSArray *a, unsigned i) { return [[a objectAtIndex:i] rectValue].origin.y; }

static NSArray *waitCount (unsigned n, double t) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:t];
    while ([bubbles () count] != n && [end timeIntervalSinceNow] > 0) spin (0.1);
    spin (0.6);    /* let a slide finish */
    return bubbles ();
}

static void unusedClick (NSRect r) __attribute__((unused));
static void unusedClick (NSRect r) {
    CGPoint p = CGPointMake (NSMidX (r), NSMidY (r));
    CGEventRef move = CGEventCreateMouseEvent (NULL, kCGEventMouseMoved, p, kCGMouseButtonLeft);
    CGEventRef down = CGEventCreateMouseEvent (NULL, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent (NULL, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
    CGEventPost (kCGHIDEventTap, move); spin (0.3);
    CGEventPost (kCGHIDEventTap, down); spin (0.05);
    CGEventPost (kCGHIDEventTap, up);
    CFRelease (move); CFRelease (down); CFRelease (up);
    /* park the pointer away from the corner, so no bubble waits for it to leave */
    CGEventRef away = CGEventCreateMouseEvent (NULL, kCGEventMouseMoved, CGPointMake (200, 400), kCGMouseButtonLeft);
    CGEventPost (kCGHIDEventTap, away); CFRelease (away);
}

@interface Tester : NSObject <GrowlApplicationBridgeDelegate> {
@public
    BOOL ready, expectStay;
    id clicked;
}
@end

@implementation Tester
- (NSDictionary *)registrationDictionaryForGrowl {
    NSArray *all = [NSArray arrayWithObject:@"Stack"];
    return [NSDictionary dictionaryWithObjectsAndKeys:all, GROWL_NOTIFICATIONS_ALL, all, GROWL_NOTIFICATIONS_DEFAULT, nil];
}
- (NSString *)applicationNameForGrowl { return @"StackTest"; }
- (void)growlIsReady { ready = YES; }
- (void)growlNotificationWasClicked:(id)context { [clicked release]; clicked = [context retain]; }

- (void)note:(NSString *)name sticky:(BOOL)sticky {
    [GrowlApplicationBridge notifyWithTitle:[NSString stringWithFormat:@"Note %@", name]
                                description:@"stacktest: bubbles should move up when one above leaves"
                           notificationName:@"Stack" iconData:nil priority:0 isSticky:sticky clickContext:name];
}

- (void)run {
    CGEventRef away = CGEventCreateMouseEvent (NULL, kCGEventMouseMoved, CGPointMake (200, 400), kCGMouseButtonLeft);
    CGEventPost (kCGHIDEventTap, away); CFRelease (away);
    [GrowlApplicationBridge setWillRegisterWhenGrowlIsReady:YES];
    [GrowlApplicationBridge setGrowlDelegate:self];
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:30];
    while (![GrowlApplicationBridge isGrowlRunning] && [end timeIntervalSinceNow] > 0) spin (0.2);
    expect ([GrowlApplicationBridge isGrowlRunning], @"Growl is running");
    spin (3);   /* registration */
    expect ([bubbles () count] == 0, @"no bubbles to start with");

    [self note:@"A" sticky:NO];
    spin (2.5);
    [self note:@"B" sticky:NO];
    spin (0.3);
    [self note:@"C" sticky:YES];
    NSArray *three = waitCount (3, 10);
    expect ([three count] == 3, [NSString stringWithFormat:@"three bubbles on screen (%u)", [three count]]);
    if ([three count] != 3) return;
    float y0 = top (three, 0), y1 = top (three, 1), y2 = top (three, 2);
    expect (y0 < y1 && y1 < y2, [NSString stringWithFormat:@"stacked down from the top (%.0f, %.0f, %.0f)", y0, y1, y2]);

    NSArray *two = waitCount (2, 20);    /* A times out; B is still up for about 2 s */
    expect ([two count] == 2, @"A left by itself");
    if ([two count] != 2) return;
    BOOL moved = fabsf (top (two, 0) - y0) < 2 && fabsf (top (two, 1) - y1) < 2;
    BOOL stayed = fabsf (top (two, 0) - y1) < 2 && fabsf (top (two, 1) - y2) < 2;
    if (expectStay)
        expect (stayed, [NSString stringWithFormat:@"official Growl: B and C stay put (%.0f, %.0f)", top (two, 0), top (two, 1)]);
    else
        expect (moved, [NSString stringWithFormat:@"B and C moved up into A's and B's places (%.0f, %.0f; want %.0f, %.0f)",
                        top (two, 0), top (two, 1), y0, y1]);

    NSArray *one = waitCount (1, 20);    /* B times out */
    expect ([one count] == 1, @"B left by itself");
    if ([one count] == 1) {
        if (expectStay)
            expect (fabsf (top (one, 0) - y2) < 2, [NSString stringWithFormat:@"official Growl: C stays put (%.0f)", top (one, 0)]);
        else
            expect (fabsf (top (one, 0) - y0) < 2, [NSString stringWithFormat:@"C moved to the top (%.0f; want %.0f)", top (one, 0), y0]);
    }
}
@end

int main (int argc, char **argv) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [NSApplication sharedApplication];
    Tester *t = [[Tester alloc] init];
    t->expectStay = argc > 1 && strcmp (argv[1], "expect-stay") == 0;
    [t run];
    printf ("stacktest: %s (%d failed)\n", failures ? "FAILED" : "all passed", failures);
    [pool release];
    return failures ? 1 : 0;
}
