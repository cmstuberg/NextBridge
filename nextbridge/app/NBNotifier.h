/* NBNotifier: NextBridge's Growl notes (Growl.framework in the app; Growl 1.2.x on 10.5, 1.1.x
 * on 10.4). Every note type can be switched off on its own in Preferences (user's wish: "notifications
 * could get overwhelming"); each type is also registered with Growl, so its look can be set there.
 * Types: links (NBNoteLinkReady, NBNoteFailed) and the agent's (the "type" of its status events:
 * "Sync started" (off by default: it's the chatty one), "Sync finished", "Conflict", "Sync problem",
 * "Deletes waiting"). A new type goes into +allTypes with a description.
 *
 * -note:... answers NO when nothing was shown (type switched off, or Growl not running), so the
 * app can fall back to its menu. Main thread only. 10.4+, manual retain/release. */
#import <Cocoa/Cocoa.h>

extern NSString *const NBNoteLinkReady;
extern NSString *const NBNoteFailed;
extern NSString *const NBNoteSyncStarted;
extern NSString *const NBNoteSyncFinished;
extern NSString *const NBNoteConflict;
extern NSString *const NBNoteSyncProblem;
extern NSString *const NBNoteDeletes;

@interface NBNotifier : NSObject {
  int posted;                          /* notes handed to Growl (tests) */
}
+ (NSArray *)allTypes;                 /* in the order Preferences lists them */
+ (NSString *)describe:(NSString *)type;   /* the checkbox's words */
+ (BOOL)isEnabled:(NSString *)type;    /* NSUserDefaults "Notify <type>"; default YES but "Sync started" */
+ (void)setEnabled:(BOOL)on forType:(NSString *)type;
- (BOOL)isGrowlRunning;
- (BOOL)isGrowlInstalled;
- (BOOL)note:(NSString *)type title:(NSString *)title text:(NSString *)text;
- (int)posted;
@end
