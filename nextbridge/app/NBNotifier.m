#import "NBNotifier.h"
#import <Growl/Growl.h>

NSString *const NBNoteLinkReady = @"Link ready";
NSString *const NBNoteFailed = @"Upload or link failed";
NSString *const NBNoteSyncStarted = @"Sync started";
NSString *const NBNoteSyncFinished = @"Sync finished";
NSString *const NBNoteConflict = @"Conflict";
NSString *const NBNoteSyncProblem = @"Sync problem";
NSString *const NBNoteDeletes = @"Deletes waiting";

@interface NBNotifier (Growl) <GrowlApplicationBridgeDelegate>
@end

@implementation NBNotifier

+ (NSArray *)allTypes {
  return [NSArray arrayWithObjects:NBNoteLinkReady, NBNoteFailed, NBNoteSyncStarted, NBNoteSyncFinished,
          NBNoteConflict, NBNoteDeletes, NBNoteSyncProblem, nil];
}
+ (NSString *)describe:(NSString *)t {
  if ([t isEqualToString:NBNoteLinkReady]) return @"A link is ready (it's on the clipboard)";
  if ([t isEqualToString:NBNoteFailed]) return @"An upload or a link didn't work";
  if ([t isEqualToString:NBNoteSyncStarted]) return @"A sync starts";
  if ([t isEqualToString:NBNoteSyncFinished]) return @"A sync finished (what changed)";
  if ([t isEqualToString:NBNoteConflict]) return @"A file was edited in two places";
  if ([t isEqualToString:NBNoteDeletes]) return @"Many deletes wait for your answer";
  if ([t isEqualToString:NBNoteSyncProblem]) return @"A folder couldn't sync";
  return t;
}
+ (NSString *)key:(NSString *)t { return [@"Notify " stringByAppendingString:t]; }
+ (BOOL)isEnabled:(NSString *)t {
  id v = [[NSUserDefaults standardUserDefaults] objectForKey:[self key:t]];
  return v ? [v boolValue] : ![t isEqualToString:NBNoteSyncStarted];
}
+ (void)setEnabled:(BOOL)on forType:(NSString *)t {
  [[NSUserDefaults standardUserDefaults] setBool:on forKey:[self key:t]];
  [[NSUserDefaults standardUserDefaults] synchronize];
}

- (id)init {
  if ((self = [super init])) {
    /* register again whenever Growl (re)starts, or it drops our notes */
    [GrowlApplicationBridge setWillRegisterWhenGrowlIsReady:YES];
    [GrowlApplicationBridge setGrowlDelegate:self];
  }
  return self;
}

- (BOOL)isGrowlRunning { return [GrowlApplicationBridge isGrowlRunning]; }
- (BOOL)isGrowlInstalled { return [GrowlApplicationBridge isGrowlInstalled]; }
- (int)posted { return posted; }

- (BOOL)note:(NSString *)type title:(NSString *)title text:(NSString *)text {
  if (![NBNotifier isEnabled:type] || ![self isGrowlRunning]) return NO;
  [GrowlApplicationBridge notifyWithTitle:title description:text notificationName:type iconData:nil
                                 priority:[type isEqualToString:NBNoteFailed] ? 1 : 0 isSticky:NO clickContext:nil];
  posted++;
  return YES;
}

/* ---- GrowlApplicationBridgeDelegate ---- */
- (NSDictionary *)registrationDictionaryForGrowl {
  NSArray *all = [NBNotifier allTypes]; NSMutableDictionary *d = [NSMutableDictionary dictionary]; unsigned i;
  for (i = 0; i < [all count]; i++) [d setObject:[NBNotifier describe:[all objectAtIndex:i]] forKey:[all objectAtIndex:i]];
  return [NSDictionary dictionaryWithObjectsAndKeys:all, GROWL_NOTIFICATIONS_ALL, all, GROWL_NOTIFICATIONS_DEFAULT,
          d, GROWL_NOTIFICATIONS_DESCRIPTIONS, nil];
}
- (NSString *)applicationNameForGrowl { return @"NextBridge"; }
@end
