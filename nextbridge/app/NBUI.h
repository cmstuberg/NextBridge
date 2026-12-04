/* Small nib-less Cocoa helpers (10.4 APIs). */
#import <Cocoa/Cocoa.h>

#define NB_ELLIPSIS "\xe2\x80\xa6"
#define NB_DASH     "\xe2\x80\x93"
#define NB_BULLET   "\xe2\x80\xa2"

/* UTF-8 C string -> NSString (keeps @"" literals ASCII) */
#define U(s) [NSString stringWithUTF8String:(s)]

/* A number from the engine's text or a plist. NSString has no -longLongValue
   (or -boolValue) before 10.5, so never send those to a string: on Tiger the
   call throws and the whole reply is lost. */
static inline long long NBLongLong(id v) {
  if (!v) return 0;
  if ([v isKindOfClass:[NSNumber class]]) return [v longLongValue];
  return strtoll([[v description] UTF8String], NULL, 10);
}

NSTextField *NBLabel (NSView *parent, NSRect frame, NSString *text, float size, BOOL bold);
/* right-aligned label for a form row */
NSTextField *NBFormLabel (NSView *parent, NSRect frame, NSString *text);
NSTextField *NBWrappingLabel (NSView *parent, NSRect frame, NSString *text, float size);
NSTextField *NBField (NSView *parent, NSRect frame, BOOL secure);
NSButton *NBButton (NSView *parent, NSRect frame, NSString *title, id target, SEL action);
NSButton *NBCheckbox (NSView *parent, NSRect frame, NSString *title, id target, SEL action);
NSPopUpButton *NBPopUp (NSView *parent, NSRect frame, NSArray *titles, id target, SEL action);
NSWindow *NBWindow (float w, float h, NSString *title, BOOL resizable, id delegate);
/* Right-aligned buttons, each sized to its title; the last answers Return. */
void NBButtonRow (NSView *parent, float right, float y, NSArray *buttons);

/* "20:31" today, "Mon 20:31" this week, "11/24 20:31" otherwise */
NSString *NBShortTime (long long unixTime);
/* Whole view -> PNG (tests and review). */
BOOL NBSnapshot (NSView *v, NSString *path);
/* a one-line question in its own modal panel (10.4: no NSAlert accessory view); nil = cancelled */
NSString *NBAskText (NSString *title, NSString *value, NSString *button);

/* The menu bar icon: a speech bubble, filled when there's something unread,
 * faded when not connected. */
NSImage *NBStatusIconUnused (BOOL unread, BOOL connected);
