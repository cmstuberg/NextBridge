#import "NBUI.h"

NSTextField *NBLabel (NSView *parent, NSRect frame, NSString *text, float size, BOOL bold) {
    NSTextField *l = [[[NSTextField alloc] initWithFrame:frame] autorelease];
    [l setBezeled:NO];
    [l setDrawsBackground:NO];
    [l setEditable:NO];
    [l setSelectable:NO];
    [l setFont:bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size]];
    [[l cell] setLineBreakMode:NSLineBreakByTruncatingTail];
    [l setStringValue:text != nil ? text : @""];
    [parent addSubview:l];
    return l;
}

NSTextField *NBFormLabel (NSView *parent, NSRect frame, NSString *text) {
    NSTextField *l = NBLabel (parent, frame, text, 13, NO);
    [l setAlignment:NSRightTextAlignment];
    return l;
}

NSTextField *NBWrappingLabel (NSView *parent, NSRect frame, NSString *text, float size) {
    NSTextField *l = NBLabel (parent, frame, text, size, NO);
    [[l cell] setWraps:YES];
    [[l cell] setLineBreakMode:NSLineBreakByWordWrapping];
    return l;
}

NSTextField *NBField (NSView *parent, NSRect frame, BOOL secure) {
    NSTextField *f = secure ? [[[NSSecureTextField alloc] initWithFrame:frame] autorelease]
                            : [[[NSTextField alloc] initWithFrame:frame] autorelease];
    [f setFont:[NSFont systemFontOfSize:13]];
    [[f cell] setScrollable:YES];
    [parent addSubview:f];
    return f;
}

NSButton *NBButton (NSView *parent, NSRect frame, NSString *title, id target, SEL action) {
    NSButton *b = [[[NSButton alloc] initWithFrame:frame] autorelease];
    [b setBezelStyle:NSRoundedBezelStyle];
    [b setTitle:title];
    [b setTarget:target];
    [b setAction:action];
    [parent addSubview:b];
    return b;
}

NSButton *NBCheckbox (NSView *parent, NSRect frame, NSString *title, id target, SEL action) {
    NSButton *b = [[[NSButton alloc] initWithFrame:frame] autorelease];
    [b setButtonType:NSSwitchButton];
    [b setTitle:title];
    [b setTarget:target];
    [b setAction:action];
    [parent addSubview:b];
    return b;
}

NSPopUpButton *NBPopUp (NSView *parent, NSRect frame, NSArray *titles, id target, SEL action) {
    NSPopUpButton *p = [[[NSPopUpButton alloc] initWithFrame:frame pullsDown:NO] autorelease];
    [p addItemsWithTitles:titles];
    [p setTarget:target];
    [p setAction:action];
    [parent addSubview:p];
    return p;
}

NSWindow *NBWindow (float w, float h, NSString *title, BOOL resizable, id delegate) {
    unsigned style = NSTitledWindowMask | NSClosableWindowMask | (resizable ? NSResizableWindowMask | NSMiniaturizableWindowMask : 0);
    NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect (0, 0, w, h) styleMask:style
                                                  backing:NSBackingStoreBuffered defer:YES];
    [win setTitle:title];
    [win setReleasedWhenClosed:NO];
    [win setDelegate:delegate];
    [win center];
    return win;
}

void NBButtonRow (NSView *parent, float right, float y, NSArray *buttons) {
    float x = right;
    int i;
    for (i = [buttons count] - 1; i >= 0; i--) {
        NSButton *b = [buttons objectAtIndex:i];
        [b sizeToFit];
        NSRect f = [b frame];
        f.size.width = MAX (f.size.width + 12, 90);
        f.size.height = 32;
        x -= f.size.width;
        f.origin = NSMakePoint (x, y);
        [b setFrame:f];
        if ([b superview] == nil) [parent addSubview:b];
    }
    if ([buttons count]) [[buttons lastObject] setKeyEquivalent:@"\r"];
}

NSString *NBShortTime (long long t) {
    NSCalendarDate *d = [NSCalendarDate dateWithTimeIntervalSince1970:(NSTimeInterval) t];
    NSCalendarDate *now = [NSCalendarDate calendarDate];
    if ([d yearOfCommonEra] == [now yearOfCommonEra] && [d dayOfYear] == [now dayOfYear])
        return [d descriptionWithCalendarFormat:@"%H:%M"];
    if ([now timeIntervalSinceDate:d] < 6 * 86400 && [now timeIntervalSinceDate:d] > 0)
        return [d descriptionWithCalendarFormat:@"%a %H:%M"];
    return [d descriptionWithCalendarFormat:@"%m/%d %H:%M"];
}

BOOL NBSnapshot (NSView *v, NSString *path) {
    [v display];
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:[v bounds]];
    [v cacheDisplayInRect:[v bounds] toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSPNGFileType properties:[NSDictionary dictionary]];
    return [png writeToFile:path atomically:YES];
}

NSImage *NBStatusIconUnused (BOOL unread, BOOL connected) {
    NSImage *img = [[[NSImage alloc] initWithSize:NSMakeSize (18, 16)] autorelease];
    [img lockFocus];
    NSColor *ink = [[NSColor blackColor] colorWithAlphaComponent:connected ? 0.85 : 0.35];
    [ink set];
    /* bubble body */
    NSRect body = NSMakeRect (1.5, 4.5, 15, 10);
    NSBezierPath *p = [NSBezierPath bezierPath];
    float r = 3.5;
    [p moveToPoint:NSMakePoint (NSMinX (body) + r, NSMinY (body))];
    [p lineToPoint:NSMakePoint (6.5, NSMinY (body))];
    [p lineToPoint:NSMakePoint (4, 1)];             /* tail */
    [p lineToPoint:NSMakePoint (9, NSMinY (body))];
    [p appendBezierPathWithArcFromPoint:NSMakePoint (NSMaxX (body), NSMinY (body))
                                toPoint:NSMakePoint (NSMaxX (body), NSMaxY (body)) radius:r];
    [p appendBezierPathWithArcFromPoint:NSMakePoint (NSMaxX (body), NSMaxY (body))
                                toPoint:NSMakePoint (NSMinX (body), NSMaxY (body)) radius:r];
    [p appendBezierPathWithArcFromPoint:NSMakePoint (NSMinX (body), NSMaxY (body))
                                toPoint:NSMakePoint (NSMinX (body), NSMinY (body)) radius:r];
    [p appendBezierPathWithArcFromPoint:NSMakePoint (NSMinX (body), NSMinY (body))
                                toPoint:NSMakePoint (NSMaxX (body), NSMinY (body)) radius:r];
    [p closePath];
    [p setLineWidth:1.3];
    if (unread) {
        [p fill];
        [[NSColor whiteColor] set];
    } else {
        [p stroke];
    }
    /* three dots */
    int i;
    for (i = 0; i < 3; i++)
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect (4.6 + i * 3.4, 8.4, 2.2, 2.2)] fill];
    [img unlockFocus];
    return img;
}

/* A one-line question (NSAlert's accessory view is 10.5+): returns the trimmed answer, or nil. */
@interface NBAskDelegate : NSObject @end
@implementation NBAskDelegate
- (void)ok:(id)s { (void)s; [NSApp stopModalWithCode:NSOKButton]; }
- (void)cancel:(id)s { (void)s; [NSApp stopModalWithCode:NSCancelButton]; }
@end
NSString *NBAskText (NSString *title, NSString *value, NSString *button) {
    NBAskDelegate *d = [[[NBAskDelegate alloc] init] autorelease];
    NSWindow *w = [[[NSPanel alloc] initWithContentRect:NSMakeRect (0, 0, 380, 118) styleMask:NSTitledWindowMask
                                                backing:NSBackingStoreBuffered defer:NO] autorelease];
    NSView *v = [w contentView];
    NSTextField *f;
    NSButton *ok, *cancel;
    int code;
    NBWrappingLabel (v, NSMakeRect (20, 80, 340, 30), title, 13);
    f = NBField (v, NSMakeRect (20, 52, 340, 22), NO);
    [f setStringValue:value != nil ? value : @""];
    cancel = NBButton (v, NSZeroRect, @"Cancel", d, @selector(cancel:));
    ok = NBButton (v, NSZeroRect, button, d, @selector(ok:));
    NBButtonRow (v, 366, 8, [NSArray arrayWithObjects:cancel, ok, nil]);
    [cancel setKeyEquivalent:@"\033"];
    [w center];
    [w makeFirstResponder:f];
    [NSApp activateIgnoringOtherApps:YES];
    code = [NSApp runModalForWindow:w];
    [w orderOut:nil];
    if (code != NSOKButton) return nil;
    return [[f stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}
