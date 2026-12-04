#import "NBLoginItem.h"

static CFStringRef domain (void) {
    const char *d = getenv ("NEXTBRIDGE_LOGIN_DOMAIN");
    return d != NULL && *d ? (CFStringRef) [NSString stringWithUTF8String:d] : CFSTR ("loginwindow");
}
#define KEY CFSTR ("AutoLaunchedApplicationDictionary")

static NSArray *items (void) {
    CFPreferencesAppSynchronize (domain ());
    NSArray *a = [(NSArray *) CFPreferencesCopyValue (KEY, domain (), kCFPreferencesCurrentUser, kCFPreferencesAnyHost) autorelease];
    return [a isKindOfClass:[NSArray class]] ? a : [NSArray array];
}

/* the same app by path; also an older copy of NextBridge elsewhere counts as "ours" */
static BOOL isOurs (NSDictionary *d, NSString *appPath) {
    NSString *p = [d isKindOfClass:[NSDictionary class]] ? [d objectForKey:@"Path"] : nil;
    if (![p isKindOfClass:[NSString class]]) return NO;
    return [[p stringByStandardizingPath] isEqualToString:[appPath stringByStandardizingPath]] ||
           [[p lastPathComponent] isEqualToString:[appPath lastPathComponent]];
}

@implementation NBLoginItem

+ (BOOL)isEnabledForPath:(NSString *)appPath {
    NSEnumerator *e = [items () objectEnumerator];
    NSDictionary *d;
    while ((d = [e nextObject]))
        if (isOurs (d, appPath) && [[[d objectForKey:@"Path"] stringByStandardizingPath]
                                     isEqualToString:[appPath stringByStandardizingPath]]) return YES;
    return NO;
}

+ (void)setEnabled:(BOOL)on forPath:(NSString *)appPath {
    NSMutableArray *a = [NSMutableArray array];
    NSEnumerator *e = [items () objectEnumerator];
    NSDictionary *d;
    while ((d = [e nextObject])) if (!isOurs (d, appPath)) [a addObject:d];
    if (on) [a addObject:[NSDictionary dictionaryWithObjectsAndKeys:appPath, @"Path",
                          [NSNumber numberWithBool:NO], @"Hide", nil]];
    CFPreferencesSetValue (KEY, (CFArrayRef) a, domain (), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize (domain ());
}
@end
